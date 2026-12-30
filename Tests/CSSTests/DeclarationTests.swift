import CoreGraphics
import DOM
import Foundation
import Testing

@testable import CSS

@Suite("CSS declaration recovery")
struct DeclarationTests {
    @Test func numberSerializationPreservesPrecisionAndExponentSpelling() {
        #expect(CSSPropertyValue.serialize(-0.0) == "0")
        #expect(CSSPropertyValue.serialize(-1) == "-1")
        #expect(CSSPropertyValue.serialize(0) == "0")
        #expect(CSSPropertyValue.serialize(1) == "1")
        #expect(CSSPropertyValue.serialize(2) == "2")

        // Short fixed decimals avoid Foundation formatting without changing output.
        #expect(CSSPropertyValue.serialize(0.2) == "0.2")
        #expect(CSSPropertyValue.serialize(0.0001) == "0.0001")
        #expect(CSSPropertyValue.serialize(1.0 / 3.0) == "0.333333333333333")

        // Exponent case depends on the platform's locale formatter.
        let locale = Locale(identifier: "en_US_POSIX")
        for value in [0.00001, 0.1234567890123456, 1e200, Double.greatestFiniteMagnitude] {
            #expect(CSSPropertyValue.serialize(value) == String(format: "%.15g", locale: locale, value))
        }
    }

    @Test("recovery keeps declarations after an escaped closing brace")
    func escapedBraceDoesNotCloseRule() {
        let node = Node(tag: "div", attributes: ["class": "parser"])
        let sheet = StyleSheet(
            #".parser { margin: 0 5em 1em; padding: 0 1em; width: 2em; height: 1em; error: \}; background: yellow; color: blue; } .parser { height: 3em; }"#,
            viewportWidth: 800
        )
        let style = sheet.style(for: node)

        #expect(style["margin-right"] == "5em")
        #expect(style["padding-left"] == "1em")
        #expect(style["width"] == "2em")
        #expect(style["height"] == "3em")
        #expect(style["background-color"] == "yellow")
        #expect(style["color"] == "blue")
        #expect(style["error"] == nil)
    }

    @Test("invalid declarations do not replace earlier valid values")
    func invalidDeclarationsAreDiscarded() {
        let node = Node(tag: "div", attributes: ["class": "parser"])
        let sheet = StyleSheet(
            """
            .parser {
                width: 2em; border: 1px solid black; background: yellow; border-radius: max(1px, 2%);
                width: 200; border: 5em solid red ! error; background: red pink;
                background: sin(1); border-radius: sign(-2px);
            }
            """,
            viewportWidth: 800
        )
        let style = sheet.style(for: node)

        #expect(style["width"] == "2em")
        #expect(style["border-top-width"] == "1px")
        #expect(style["border-top-style"] == "solid")
        #expect(style["border-top-color"] == "black")
        #expect(style["border-top-left-radius"] == "max(1px, 2%)")
        #expect(style["background-color"] == "yellow")
    }

    @Test func environmentFunctionsDeferPropertyGrammarButRejectMalformedArguments() {
        for input in ["env(future 1.5, 1px)", "env(missing,)", "max(1px, env(future))"] {
            #expect(CSSParser.normalizedValue(input, for: "width") == input)
        }
        for input in ["env()", "env({}, red)", "env(name {1})", "env(name, {red} blue)", "var(--x, env())"] {
            #expect(CSSParser.normalizedValue(input, for: "color") == nil)
        }
        #expect(StyleSheet.supports("color: env(unknown, {rgb(1, 2, 3)})"))
        #expect(!StyleSheet.supports("color: env(, red)"))
    }

    @Test func imageSetValidationInSupports() {
        #expect(StyleSheet.supports(#"background-image: image-set("a.png" 1x, url(b.png) 2x)"#))
        #expect(
            StyleSheet.supports(#"background-image: -webkit-image-set("a.png" type("image/png") 96dpi)"#)
        )
        #expect(StyleSheet.supports("background-image: image-set(linear-gradient(red, blue) 1x)"))
        #expect(!StyleSheet.supports("background-image: image-set()"))
        #expect(!StyleSheet.supports(#"background-image: image-set("a.png" -2x)"#))
        #expect(!StyleSheet.supports(#"background-image: image-set("a.png" 1x,)"#))
    }

    @Test func transformBoxValidation() {
        for value in ["content-box", "border-box", "fill-box", "stroke-box", "view-box"] {
            #expect(StyleSheet.supports("transform-box: \(value)"))
        }
        #expect(CSSParser.normalizedValue("FILL-BOX", for: "transform-box") == "fill-box")
        for invalid in ["", "padding-box", "margin-box", "none", "fill-box view-box"] {
            #expect(!StyleSheet.supports("transform-box: \(invalid)"))
        }
    }

    @Test func rubyAlignAndPositionValidationAndInheritance() {
        for value in ["start", "center", "space-between", "space-around"] {
            #expect(StyleSheet.supports("ruby-align: \(value)"))
        }
        for value in ["over", "under"] {
            #expect(StyleSheet.supports("ruby-position: \(value)"))
        }
        #expect(CSSParser.normalizedValue("SPACE-BETWEEN", for: "ruby-align") == "space-between")
        #expect(CSSParser.normalizedValue("UNDER", for: "ruby-position") == "under")
        for invalid in ["", "left", "end", "justify", "start center"] {
            #expect(!StyleSheet.supports("ruby-align: \(invalid)"))
        }
        for invalid in ["", "left", "right", "alternate", "over under"] {
            #expect(!StyleSheet.supports("ruby-position: \(invalid)"))
        }
        let sheet = StyleSheet(
            """
            p { ruby-align: start; ruby-align: bogus; ruby-position: under; ruby-position: bogus; }
            """,
            viewportWidth: 320
        )
        let parent = sheet.style(for: Node(tag: "p"))
        #expect(parent["ruby-align"] == "start")
        #expect(parent["ruby-position"] == "under")
        let child = sheet.style(for: Node(tag: "rt"), inheriting: parent)
        #expect(child["ruby-align"] == "start")
        #expect(child["ruby-position"] == "under")
    }

    @Test func backgroundBlendModeValidation() {
        let modes = [
            "normal", "multiply", "screen", "overlay", "darken", "lighten",
            "color-dodge", "color-burn", "hard-light", "soft-light",
            "difference", "exclusion", "hue", "saturation", "color", "luminosity",
        ]
        for mode in modes {
            #expect(StyleSheet.supports("background-blend-mode: \(mode)"))
        }
        #expect(StyleSheet.supports("background-blend-mode: multiply, SCREEN, difference"))
        #expect(
            CSSParser.normalizedValue("MULTIPLY, Screen", for: "background-blend-mode") == "multiply, screen"
        )
        for invalid in [
            "", "dodge", "plus-lighter", "multiply,", ",screen", "multiply, , screen", "multiply screen",
        ] {
            #expect(!StyleSheet.supports("background-blend-mode: \(invalid)"))
        }
        let sheet = StyleSheet(
            "div { background-blend-mode: screen, multiply; background-blend-mode: invalid; }",
            viewportWidth: 320
        )
        #expect(sheet.style(for: Node(tag: "div"))["background-blend-mode"] == "screen, multiply")
    }

    @Test func colorMixRespectsFallbacksAndCustomProperties() {
        #expect(StyleSheet.supports("color: color-mix(red)"))
        #expect(
            StyleSheet.propertyValue("color-mix(red 40%)", for: "color") == "color-mix(in oklab, red 40%)"
        )
        #expect(parseColor("color-mix(40% blue)") == parseColor("color-mix(in oklab, blue 40%)"))
        #expect(!StyleSheet.supports("color: color-mix()"))
        #expect(!StyleSheet.supports("color: color-mix(in hsl)"))
        #expect(!StyleSheet.supports("color: color-mix(red,)"))
        let sheet = StyleSheet(
            """
            p { --ink: #00f; color: color-mix(in srgb, red, lime);
                color: color-mix(in srgb, red 110%, blue);
                background: color-mix(in oklab, var(--ink) 50%, transparent);
                background: color-mix(in unknown-space, red, blue) }
            """,
            viewportWidth: 320
        )
        let style = sheet.style(for: Node(tag: "p"))
        #expect(style["color"].flatMap(parseColor) == SIMD4<Float>(0.5, 0.5, 0, 1))
        let background = style["background-color"].flatMap(parseColor)
        #expect(background != nil)
        if let background {
            #expect(abs(background.x) < 0.001)
            #expect(abs(background.y) < 0.001)
            #expect(abs(background.z - 1) < 0.001)
            #expect(abs(background.w - 0.5) < 0.001)
        }
    }

    @Test(
        "color components take calculations, none and plain percentages",
        arguments: [
            ("hsl(120 60 40)", 0x29A329), ("hsl(calc(100 + 20) 60% 40%)", 0x29A329),
            ("hsl(calc(.25turn + 30deg), 60%, 40%)", 0x29A329), ("rgb(100 none 200)", 0x6400C8),
            ("rgb(calc(10 * 2) 20% 30)", 0x14331E), ("rgb(20%, calc(10% + 10%), 0%)", 0x333300),
            ("rgb(calc(infinity) calc(NaN) 0)", 0xFF0000), ("hwb(120 20 30)", 0x33B333),
            ("rgb(1,2,3,1)", 0x010203), ("rgb(from red calc(r / 5) g b)", 0x330000),
            ("light-dark(red, blue)", 0xFF0000),
        ]
    )
    func colorComponents(_ source: String, _ hex: Int) throws {
        #expect(StyleSheet.supports("color: \(source)"))
        let color = try #require(GradientColor(source)).rgba
        for (channel, shift) in [(color.x, 16), (color.y, 8), (color.z, 0)] {
            #expect(Int((channel * 255).rounded()) == (hex >> shift) & 0xFF)
        }
        #expect(color.w == 1)
    }

    @Test("serializedCSSColor formats alpha with POSIX %.6g and parses hex 3/4/6/8")
    func serializedColorAlphaAndHexParsing() {
        #expect(serializedCSSColor(SIMD4<Float>(1, 0, 0, 0)) == "rgba(255, 0, 0, 0)")
        #expect(serializedCSSColor(SIMD4<Float>(1, 0, 0, -0.0)) == "rgba(255, 0, 0, -0)")
        #expect(serializedCSSColor(SIMD4<Float>(1, 0, 0, 0.00001)) == "rgba(255, 0, 0, 1e-05)")
        #expect(serializedCSSColor(SIMD4<Float>(0, 0.5, 1, 0.5)) == "rgba(0, 128, 255, 0.5)")
        #expect(serializedCSSColor(SIMD4<Float>(0, 0, 0, 0.3333333)) == "rgba(0, 0, 0, 0.333333)")
        #expect(serializedCSSColor(SIMD4<Float>(0, 0, 0, 0.1234567)) == "rgba(0, 0, 0, 0.123457)")
        #expect(serializedCSSColor(SIMD4<Float>(0, 0, 0, Float(1).nextDown)) == "rgba(0, 0, 0, 1)")
        #expect(serializedCSSColor(SIMD4<Float>(0, 0, 0, 0.9999999)) == "rgba(0, 0, 0, 1)")
        #expect(serializedCSSColor(SIMD4<Float>(0, 0, 0, 1)) == "rgb(0, 0, 0)")

        let posix = Locale(identifier: "en_US_POSIX")
        for alphaByte in 0..<255 {
            let alpha = Float(alphaByte) / 255
            let expected =
                "rgba(10, 20, 30, \(String(format: "%.6g", locale: posix, Double(alpha))))"
            let color = SIMD4<Float>(10.0 / 255, 20.0 / 255, 30.0 / 255, alpha)
            #expect(serializedCSSColor(color) == expected, "alphaByte=\(alphaByte)")
        }

        // Hex 3/4/6/8 lowercase, uppercase, mixed case, whitespace trimming.
        #expect(serializedCSSColor("#f0a") == "rgb(255, 0, 170)")
        #expect(serializedCSSColor("  #F0A  ") == "rgb(255, 0, 170)")
        #expect(serializedCSSColor("#f0a8") == "rgba(255, 0, 170, 0.533333)")
        #expect(serializedCSSColor("#F0A8") == "rgba(255, 0, 170, 0.533333)")
        #expect(serializedCSSColor("#112233") == "rgb(17, 34, 51)")
        #expect(serializedCSSColor("#112233FF") == "rgb(17, 34, 51)")
        #expect(serializedCSSColor("#11223300") == "rgba(17, 34, 51, 0)")
        #expect(serializedCSSColor("#1a2B3c80") == "rgba(26, 43, 60, 0.501961)")

        for invalid in ["#", "#1", "#12", "#12345", "#1234567", "#123456789", "#ggg", "#1234zz"] {
            #expect(serializedCSSColor(invalid) == nil, "Expected invalid hex: \(invalid)")
        }
    }

    @Test(
        "malformed color functions do not replace an earlier color",
        arguments: [
            "rgb(1 2 3 4)", "rgb(1, none, 3)", "rgb(10%, 20, 30)", "rgb(1 2)", "rgb(1 2 3 /)", "rgb(1,2 3)",
            "hsl(120, 60, 40)", "hwb(120, 20%, 30%)", "rgb(calc(50% + 10) 0 0)", "rgb(calc(1px) 0 0)",
            "hsl(from red calc(h + 10deg) s l)", "light-dark(red)",
        ]
    )
    func malformedColors(_ source: String) {
        #expect(!StyleSheet.supports("color: \(source)"))
        let css =
            "p { background: red; background: \(source); border: 1px solid red; border: 1px solid \(source) }"
        let style = StyleSheet(css, viewportWidth: 320).style(for: Node(tag: "p"))
        #expect(style["background-color"] == "red")
        #expect(style["border-top-color"] == "red")
    }

    /// The color property refers to the parent's color and hands the result to its descendants.
    @Test("currentcolor inside a color function")
    func dependentColors() throws {
        let sheet = StyleSheet(
            """
            p { color: color-mix(in srgb, currentcolor 50%, transparent);
                background: rgb(from currentcolor r g b / .5) }
            """,
            viewportWidth: 320
        )
        let style = sheet.style(for: Node(tag: "p"), inheriting: ["color": "blue"])
        #expect(style["color"].flatMap(parseColor) == SIMD4(0, 0, 1, 0.5))
        let background = try #require(style["background-color"])
        #expect(parseColor(background) == nil)
        #expect(parseColor(background, currentColor: SIMD4(1, 0, 0, 1)) == SIMD4(1, 0, 0, 0.5))
    }

    @Test("Computed colors retain native components when read or used as currentColor")
    func computedColorSpaces() throws {
        func resolved(_ style: ComputedStyle, _ property: String = "color") -> String {
            CSSResolvedStyle(style: style, viewport: .zero, rootFontSize: { 16 }, box: nil)
                .value(for: property)
        }
        for (input, expected) in [
            ("lab(50% 40 20)", "lab(50 40 20)"),
            ("lch(40% none 0.5turn / 75%)", "lch(40 none 180 / 0.75)"),
            ("color(display-p3 1.1 0 0 / none)", "color(display-p3 1.1 0 0 / none)"),
            ("color(xyz 0.4 0.5 0.6)", "color(xyz-d65 0.4 0.5 0.6)"),
            ("color-mix(in hsl, red, blue)", "color(srgb 1 0 1)"),
            ("color-mix(oklab(0.5 0.1 0))", "oklab(0.5 0.1 0)"),
            ("hsl(120 100% 50%)", "rgb(0, 255, 0)"),
            ("hsl(none 100% 50% / .5)", "hsl(none 100% 50% / 0.5)"),
            ("hwb(.25turn none 25% / none)", "hwb(90 none 25% / none)"),
            ("rgb(none 255 0)", "color(srgb none 1 0)"),
            ("rgb(120% -20% 20% / 150%)", "rgb(255, 0, 51)"),
            ("rgb(from red 120% -20% 20% / 150%)", "color(srgb 1.2 -0.2 0.2)"),
        ] {
            #expect(resolved(["color": input]) == expected)
        }
        let sheet = StyleSheet(
            """
            @property --tone { syntax: "<color>"; inherits: false; initial-value: color(display-p3 1 0 0) }
            p { color: var(--tone);
                background: color-mix(in display-p3, currentColor, black);
                border-color: color(from currentColor display-p3 calc(r * .5) g b) }
            i { color: color-mix(in display-p3, currentColor, black) }
            b { color: contrast-color(currentColor) }
            """,
            viewportWidth: 320
        )
        let style = sheet.style(for: Node(tag: "p"))
        let ink = try #require(style.colorRGBA)
        let expected = "color(display-p3 0.5 0 0)"
        for property in ["background-color", "border-top-color"] {
            #expect(resolved(style, property) == expected)
            #expect(style.resolvedColorProperty(property, currentColor: ink) == parseColor(expected))
        }
        #expect(resolved(sheet.style(for: Node(tag: "i"), inheriting: style)) == expected)
        #expect(resolved(sheet.style(for: Node(tag: "b"), inheriting: style)) == "rgb(0, 0, 0)")
        for relative in [
            "rgb(from currentColor r g b)", "hsl(from currentColor h s l)", "hwb(from currentColor h w b)",
        ] {
            let roundTrip = "color(from \(relative) display-p3 calc(r * .5) g b)"
            #expect(
                resolved(
                    ["color": "color(display-p3 1 0 0)", "background-color": roundTrip],
                    "background-color"
                ) == expected
            )
        }
    }

    @Test("Color scheme validation is shared by declarations, supports queries and metadata")
    func colorSchemeGrammar() {
        for invalid in [
            "only", "normal dark", "dark only light", "only only dark", "light, dark",
            "123", "dark 123", "light()", "dark / light", "inherit dark", "default",
        ] {
            #expect(!StyleSheet.supports("color-scheme: \(invalid)"))
            let sheet = StyleSheet(
                """
                p { color-scheme: light; color-scheme: \(invalid) }
                @supports (color-scheme: \(invalid)) { p { color: red } }
                """,
                viewportWidth: 320
            )
            let style = sheet.style(for: Node(tag: "p"))
            #expect(style["color-scheme"] == "light")
            #expect(style["color"] == nil)
        }
        #expect(StyleSheet.propertyValue("Only DARK extraMode", for: "color-scheme") == "dark extraMode only")
        #expect(StyleSheet.supports("color-scheme: light dark only"))
        #expect(StyleSheet.supports("color-scheme: extraMode"))
        let sheet = StyleSheet("html { color: CanvasText }", viewportWidth: 320)
        for content in ["only dark", "dark only", "dark custom", "dark /* comment */"] {
            let root = Node(tag: "html")
            let body = Node(tag: "body")
            root.append(body)
            body.append(Node(tag: "meta", attributes: ["name": "color-scheme", "content": content]))
            #expect(sheet.style(for: root).colorRGBA == SIMD4<Float>(repeating: 1))
        }
    }

    @Test(
        "light-dark follows the color scheme of the element",
        arguments: [
            ("normal", false), ("light", false), ("dark", true), ("light dark", nil), ("only dark", true),
        ] as [(String, Bool?)]
    )
    func lightDark(_ scheme: String, _ isDark: Bool?) {
        let sheet = StyleSheet(
            """
            p { color-scheme: \(scheme) }
            i { color: light-dark(red, blue); box-shadow: 0 0 light-dark(red, light-dark(lime, blue));
                content: "light-dark(a, b)" }
            """,
            viewportWidth: 320
        )
        for prefersDark in [false, true] {
            let sheet = sheet.preferring(dark: prefersDark)
            let style = sheet.style(for: Node(tag: "i"), inheriting: sheet.style(for: Node(tag: "p")))
            let color = isDark ?? prefersDark ? "blue" : "red"
            #expect(style["color"] == color)
            #expect(style["box-shadow"] == "0 0 " + color)
            #expect(style["content"] == "\"light-dark(a, b)\"")
        }
    }

    @Test("canvas gradient colors preserve CSS syntax provenance")
    func gradientColors() throws {
        let hex = try #require(GradientColor("#f00"))
        #expect(hex.rgba == SIMD4<Float>(1, 0, 0, 1))
        #expect(hex.isLegacy)

        for source in ["rgb(0, 255, 0)", "rgb(0 255 0)", "hsl(120 100% 50%)", "hwb(120 0% 0%)"] {
            #expect(GradientColor(source)?.isLegacy == true)
        }

        let mixed = try #require(GradientColor("color-mix(in srgb, #0f0, #00f)"))
        #expect(mixed.rgba == SIMD4<Float>(0, 0.5, 0.5, 1))
        #expect(!mixed.isLegacy)

        let relative = try #require(GradientColor("rgb(from red g r b)"))
        #expect(relative.rgba == SIMD4<Float>(0, 1, 0, 1))
        #expect(!relative.isLegacy)
    }

    @Test("canvas gradients parse light-dark in the light scheme")
    func gradientLightDarkColors() throws {
        let color = try #require(GradientColor("light-dark(rgb(0, 255, 0), rgb(0, 0, 255))"))
        #expect(color.rgba == SIMD4<Float>(0, 1, 0, 1))
        #expect(color.isLegacy)
        #expect(GradientColor("light-dark(currentColor, red)")?.rgba == SIMD4<Float>(0, 0, 0, 1))

        for source in [
            "light-dark(red)",
            "light-dark(red, blue, green)",
            "light-dark(red, notacolor)",
            "light-dark(red, blue) extra",
        ] {
            #expect(GradientColor(source) == nil)
        }
    }

    @Test("CSS Color 5 contrast-color() selects white or black with higher WCAG 2.1 contrast")
    func contrastColor() throws {
        let white = SIMD4<Float>(1, 1, 1, 1)
        let black = SIMD4<Float>(0, 0, 0, 1)
        let cases: [(String, SIMD4<Float>)] = [
            ("black", white),
            ("white", black),
            ("yellow", black),
            ("navy", white),
            ("blue", white),
            ("lime", black),
            ("red", black),
            ("rgb(115, 115, 115)", white),
            ("rgb(120, 120, 120)", black),
            ("rgba(0, 0, 0, 0.1)", white),
            ("rgba(255, 255, 255, 0.1)", black),
            ("contrast-color(contrast-color(navy))", black),
            ("contrast-color(contrast-color(white))", white),
        ]
        for (input, expected) in cases {
            let expression = input.hasPrefix("contrast-color(") ? input : "contrast-color(\(input))"
            #expect(parseColor(expression) == expected, "\(expression)")
        }

        // Validation and specified serialization.
        #expect(StyleSheet.supports("color: contrast-color(navy)"))
        #expect(StyleSheet.supports("background: contrast-color(navy)"))
        #expect(StyleSheet.supports("color: contrast-color(light-dark(black, white))"))
        #expect(StyleSheet.supports("color: contrast-color(currentColor)"))
        #expect(serializedSpecifiedCSSColor("contrast-color(NAVY)") == "contrast-color(navy)")
        #expect(
            serializedSpecifiedCSSColor("contrast-color(rgb(255, 255, 0))")
                == "contrast-color(rgb(255, 255, 0))"
        )
        for invalid in [
            "contrast-color()",
            "contrast-color(red, blue)",
            "contrast-color(red blue)",
            "contrast-color(notacolor)",
            "contrast-color(navy) extra",
            "contrast-color(light-dark(red))",
        ] {
            #expect(parseColor(invalid) == nil, "\(invalid)")
            #expect(serializedSpecifiedCSSColor(invalid) == nil, "\(invalid)")
            #expect(!StyleSheet.supports("color: \(invalid)"), "\(invalid)")
        }

        // Element-dependent inputs: light-dark(), system colors, and currentColor.
        let sheet = StyleSheet(
            """
            .light { color-scheme: light; color: contrast-color(light-dark(black, white)); background-color: contrast-color(Canvas); }
            .dark { color-scheme: dark; color: contrast-color(light-dark(black, white)); background-color: contrast-color(Canvas); }
            .parent { color: navy; background-color: contrast-color(currentColor); }
            .child { color: contrast-color(currentColor); }
            """,
            viewportWidth: 320
        )
        let light = sheet.style(for: Node(tag: "div", attributes: ["class": "light"]))
        #expect(light["color"].flatMap(serializedCSSColor) == "rgb(255, 255, 255)")
        #expect(light["background-color"].flatMap(serializedCSSColor) == "rgb(0, 0, 0)")

        let dark = sheet.style(for: Node(tag: "div", attributes: ["class": "dark"]))
        #expect(dark["color"].flatMap(serializedCSSColor) == "rgb(0, 0, 0)")
        #expect(dark["background-color"].flatMap(serializedCSSColor) == "rgb(255, 255, 255)")

        let parent = Node(tag: "div", attributes: ["class": "parent"])
        let child = Node(tag: "span", attributes: ["class": "child"])
        _ = parent.append(child)
        let parentStyle = sheet.style(for: parent)
        let parentResolved = CSSResolvedStyle(
            style: parentStyle,
            viewport: CGSize(width: 320, height: 240),
            rootFontSize: { 16 },
            box: nil
        )
        #expect(parentResolved.value(for: "background-color") == "rgb(255, 255, 255)")

        let childStyle = sheet.style(for: child, inheriting: parentStyle)
        #expect(childStyle["color"].flatMap(serializedCSSColor) == "rgb(255, 255, 255)")
    }

    @Test("CSS Color 4 system colors parse, serialize, compose, and follow color-scheme")
    func systemColors() throws {
        let keywords = [
            "Canvas", "CanvasText", "LinkText", "VisitedText", "ActiveText",
            "ButtonFace", "ButtonText", "ButtonBorder", "Field", "FieldText",
            "Highlight", "HighlightText", "SelectedItem", "SelectedItemText",
            "Mark", "MarkText", "GrayText", "AccentColor", "AccentColorText",
        ]
        #expect(keywords.count == 19)
        for keyword in keywords {
            #expect(StyleSheet.supports("color: \(keyword)"))
            #expect(StyleSheet.supports("background: \(keyword)"))
            #expect(StyleSheet.supports("color: \(keyword.uppercased())"))
            #expect(StyleSheet.supports("color: \(keyword.lowercased())"))
            #expect(parseColor(keyword) != nil)
            #expect(serializedSpecifiedCSSColor(keyword) == keyword.lowercased())
            #expect(GradientColor(keyword) != nil)
        }

        #expect(StyleSheet.supports("background-image: conic-gradient(Canvas, CanvasText)"))
        #expect(!StyleSheet.supports("background: NoSuchColor"))
        #expect(!StyleSheet.supports("background-image: conic-gradient(Canvas, NoSuchColor)"))

        // Composition inside color-mix(), light-dark(), and relative color syntax.
        #expect(StyleSheet.supports("background: color-mix(in srgb, Highlight 50%, Canvas)"))
        #expect(StyleSheet.supports("color: light-dark(CanvasText, AccentColor)"))
        #expect(StyleSheet.supports("color: rgb(from ButtonFace r g b / 0.5)"))
        let mixed = try #require(parseColor("color-mix(in srgb, Canvas 50%, CanvasText)"))
        #expect(abs(mixed.x - 0.5) < 0.01)
        #expect(abs(mixed.y - 0.5) < 0.01)
        #expect(abs(mixed.z - 0.5) < 0.01)
        #expect(mixed.w == 1)

        // Light vs dark scheme resolution via color-scheme and prefersDark.
        let sheet = StyleSheet(
            """
            .light { color-scheme: light; color: CanvasText; background: Canvas; }
            .dark { color-scheme: dark; color: CanvasText; background: no-repeat Canvas; border: 1px solid AccentColor; }
            .auto { color-scheme: light dark; color: BUTTONFACE; background-color: light-dark(white, Field); }
            .safe { content: "CanvasText"; color: color-mix(in srgb, Canvas 50%, CanvasText); }
            .mixed { color-scheme: dark; background-color: rgb(from CanvasText r g b / 0.5); }
            """,
            viewportWidth: 320
        )
        let root = Node(tag: "html")
        let head = Node(tag: "head")
        root.append(head)
        head.append(
            Node(
                tag: "meta",
                attributes: [
                    "name": "color-scheme", "content": "normal dark",
                ]
            )
        )
        head.append(
            Node(
                tag: "meta",
                attributes: ["name": "COLOR-SCHEME", "media": "print", "content": "light dark"]
            )
        )
        head.append(Node(tag: "meta", attributes: ["name": "color-scheme", "content": "light"]))
        let child = Node(tag: "div", attributes: ["style": "background-color: Canvas"])
        for dark in [false, true] {
            let themed = sheet.preferring(dark: dark)
            let parent = themed.style(for: root)
            let inherited = themed.style(for: child, inheriting: parent)
            #expect(inherited["color-scheme"] == nil)
            let canvas = inherited["background-color"].flatMap(serializedCSSColor)
            #expect(canvas == (dark ? "rgb(18, 18, 18)" : "rgb(255, 255, 255)"))
        }

        let lightStyle = sheet.style(for: Node(tag: "div", attributes: ["class": "light"]))
        let darkStyle = sheet.style(for: Node(tag: "div", attributes: ["class": "dark"]))
        #expect(lightStyle["color"].flatMap(serializedCSSColor) == "rgb(0, 0, 0)")
        #expect(lightStyle["background-color"].flatMap(serializedCSSColor) == "rgb(255, 255, 255)")
        #expect(darkStyle["color"].flatMap(serializedCSSColor) == "rgb(255, 255, 255)")
        #expect(darkStyle["background-color"].flatMap(serializedCSSColor) == "rgb(18, 18, 18)")
        #expect(darkStyle["border-top-color"].flatMap(serializedCSSColor) == "rgb(77, 155, 255)")

        let autoLight = sheet.style(for: Node(tag: "div", attributes: ["class": "auto"]))
        let autoDark = sheet.preferring(dark: true).style(
            for: Node(tag: "div", attributes: ["class": "auto"])
        )
        #expect(autoLight["color"].flatMap(serializedCSSColor) == "rgb(239, 239, 239)")
        #expect(autoDark["color"].flatMap(serializedCSSColor) == "rgb(107, 107, 107)")
        #expect(autoLight["background-color"].flatMap(serializedCSSColor) == "rgb(255, 255, 255)")
        #expect(autoDark["background-color"].flatMap(serializedCSSColor) == "rgb(59, 59, 59)")

        // Non-color properties and quoted strings are not rewritten.
        let safeStyle = sheet.style(for: Node(tag: "div", attributes: ["class": "safe"]))
        #expect(safeStyle["content"] == "\"CanvasText\"")
        let mixedDark = sheet.style(for: Node(tag: "div", attributes: ["class": "mixed"]))
        #expect(mixedDark["background-color"].flatMap(parseColor) == SIMD4<Float>(1, 1, 1, 0.5))

        // CSSResolvedStyle serializes resolved system colors to rgb(...).
        let resolvedDark = CSSResolvedStyle(
            style: darkStyle,
            viewport: CGSize(width: 320, height: 240),
            rootFontSize: { 16 },
            box: nil
        )
        #expect(resolvedDark.value(for: "color") == "rgb(255, 255, 255)")
        #expect(resolvedDark.value(for: "background-color") == "rgb(18, 18, 18)")
    }

    @Test("CSS numbers distinguish exponents from units and reject incomplete decimals")
    func numericDeclarations() {
        let style = StyleSheet.inlineStyle(
            """
            font-weight: +4.2e2; font-weight: 0xA; font-weight: 7.e2;
            font-width: calc(4e1% * 2); font-width: calc(50% + 1em);
            width: .5em; width: 1e+em;
            opacity: 5E+1%; opacity: 1e999
            """
        )
        #expect(style.value(for: "font-weight") == "420")
        #expect(style.value(for: "font-width") == "calc(80%)")
        #expect(style.value(for: "width") == "0.5em")
        #expect(style.value(for: "opacity") == "0.5")
    }

    @Test("CSS escapes participate in declaration names and priorities")
    func escapedIdentifiersAndImportantPriority() {
        let node = Node(tag: "div", attributes: ["class": "subject"])
        var warnings: [String] = []
        let parsed = StyleSheet.parseAuthorSheet(
            #"""
            .subject { c\6Flor: red !\69mportant; color: green;
              --note: \💡; /* ; */ MISS\49NG: 1;
              --\31Tone: blue; --\31tone: green; background-color: var(--\31Tone); }
            """#,
            viewportWidth: 800
        ) { name, line, column in
            warnings.append("\(name)@\(line):\(column)")
        }
        let sheet = StyleSheet(authorSheets: [parsed], userAgent: "", viewportWidth: 800)

        let style = sheet.style(for: node)

        #expect(warnings == ["missing@2:24"])
        #expect(style["--note"] == #"\💡"#)
        #expect(style["color"] == "red")
        #expect(style["background-color"] == "blue")
    }

    @Test("semicolon inside a braced custom-property value remains a component value")
    func bracedCustomPropertyValueDoesNotSplitDeclarations() {
        let node = Node(tag: "div", attributes: ["class": "subject"])
        let sheet = StyleSheet(
            """
            .subject {
                --component: { before; after: value };
                --resolved: var(--component);
                --outer: var(--missing, { fallback; nested: (value) });
                color: var(--component);
                background-color: green;
            }
            """,
            viewportWidth: 800
        )

        let style = sheet.style(for: node, inheriting: ["color": "purple"])

        #expect(style["--resolved"] == "{ before; after: value }")
        #expect(style["--outer"] == "{ fallback; nested: (value) }")
        #expect(style["color"] == "purple")
        #expect(style["background-color"] == "green")
    }

    @Test("background none resets the prior layers")
    func backgroundNoneResetsPriorBackground() {
        let node = Node(tag: "div", attributes: ["class": "picture"])
        let sheet = StyleSheet(
            ".picture { background: red url(example.png) right bottom / cover no-repeat fixed content-box; background: none; }",
            viewportWidth: 800
        )
        let style = sheet.style(for: node)

        #expect(style["background-color"] == "transparent")
        #expect(style["background-image"] == "none")
        #expect(style["background-position-x"] == "0%")
        #expect(style["background-position-y"] == "0%")
        #expect(style["background-size"] == "auto")
        #expect(style["background-repeat"] == "repeat")
        #expect(style["background-attachment"] == "scroll")
        #expect(style["background-origin"] == "padding-box")
        #expect(style["background-clip"] == "border-box")
    }

    @Test("tab-size validates non-negative numbers and lengths and inherits")
    func tabSizeValidationAndInheritance() {
        #expect(StyleSheet.supports("tab-size: 8"))
        #expect(StyleSheet.supports("tab-size: 4"))
        #expect(StyleSheet.supports("tab-size: 0"))
        #expect(StyleSheet.supports("tab-size: 2.5"))
        #expect(StyleSheet.supports("tab-size: 40px"))
        #expect(StyleSheet.supports("tab-size: 2em"))
        #expect(!StyleSheet.supports("tab-size: -4"))
        #expect(!StyleSheet.supports("tab-size: -10px"))
        #expect(!StyleSheet.supports("tab-size: 50%"))
        #expect(!StyleSheet.supports("tab-size: auto"))

        let parent = Node(tag: "pre")
        let child = Node(tag: "span")
        parent.append(child)
        let sheet = StyleSheet("pre { tab-size: 4; tab-size: -2 }", viewportWidth: 320)
        let parentStyle = sheet.style(for: parent)
        let childStyle = sheet.style(for: child, inheriting: parentStyle)
        #expect(parentStyle["tab-size"] == "4")
        #expect(childStyle["tab-size"] == "4")
    }

    @Test(
        "background-position-x/-y and -webkit-mask-position-x/-y validate, override shorthands, and resolve"
    )
    func backgroundAndMaskPositionLonghands() {
        #expect(StyleSheet.supports("background-position-x: 7px"))
        #expect(StyleSheet.supports("background-position-x: right 10px"))
        #expect(StyleSheet.supports("background-position-x: left, center, 25%"))
        #expect(StyleSheet.supports("background-position-y: bottom 12px"))
        #expect(StyleSheet.supports("-webkit-mask-position-x: center"))
        #expect(StyleSheet.supports("-webkit-mask-position-y: 10px, top 4px"))

        #expect(!StyleSheet.supports("background-position-x: top"))
        #expect(!StyleSheet.supports("background-position-y: left"))
        #expect(!StyleSheet.supports("background-position-x: center 10px"))
        #expect(!StyleSheet.supports("background-position-x: 10px right"))
        #expect(!StyleSheet.supports("background-position-x: 10px,"))
        #expect(!StyleSheet.supports("-webkit-mask-position-x: bottom"))
        #expect(!StyleSheet.supports("-webkit-mask-position-y: right 5px"))

        let node = Node(tag: "div")
        let resolved = { (css: String) -> CSSResolvedStyle in
            let style = StyleSheet("div { \(css) }", viewportWidth: 400).style(for: node)
            return CSSResolvedStyle(
                style: style,
                viewport: CGSize(width: 400, height: 300),
                rootFontSize: { 16 },
                box: nil
            )
        }

        let onlyX = resolved("background-position-x: 7px")
        #expect(onlyX.value(for: "background-position-x") == "7px")
        #expect(onlyX.value(for: "background-position-y") == "0%")
        #expect(onlyX.value(for: "background-position") == "7px 0%")

        let override = resolved("background-position: right 20px bottom 30px; background-position-x: 12px")
        #expect(override.value(for: "background-position-x") == "12px")
        #expect(override.value(for: "background-position-y") == "calc(100% - 30px)")
        #expect(override.value(for: "background-position") == "12px calc(100% - 30px)")

        let shorthandAfter = resolved("background-position-x: 12px; background-position: center top")
        #expect(shorthandAfter.value(for: "background-position-x") == "50%")
        #expect(shorthandAfter.value(for: "background-position-y") == "0%")
        #expect(shorthandAfter.value(for: "background-position") == "50% 0%")

        let multi = resolved("background-position-x: left, right 10px; background-position-y: 5px")
        #expect(multi.value(for: "background-position-x") == "0%, calc(100% - 10px)")
        #expect(multi.value(for: "background-position-y") == "5px")
        #expect(multi.value(for: "background-position") == "0% 5px, calc(100% - 10px) 5px")

        let mask = resolved("mask-position: 10px 20px, center; -webkit-mask-position-x: 3px, 40%")
        #expect(mask.value(for: "-webkit-mask-position-x") == "3px, 40%")
        #expect(mask.value(for: "-webkit-mask-position-y") == "20px, 50%")
        #expect(mask.value(for: "mask-position") == "3px 20px, 40% 50%")
        #expect(mask.value(for: "-webkit-mask-position") == "3px 20px, 40% 50%")

        let rejected = resolved("background-position-x: 9px; background-position-x: top")
        #expect(rejected.value(for: "background-position-x") == "9px")

        let cssom = StyleSheet.inlineStyle(
            "background-position: right 10px 20px; background-position-x: 7px"
        )
        #expect(cssom.value(for: "background-position-x") == "7px")
        let validCssom = StyleSheet.inlineStyle(
            "background-position: left top; background-position-x: right 10px"
        )
        #expect(validCssom.value(for: "background-position-x") == "right 10px")
        #expect(validCssom.value(for: "background-position-y") == "top")
        #expect(validCssom.value(for: "background-position") == "right 10px top")
    }

    @Test(
        "Backgrounds clip to text in the longhand, its prefixed spelling and the shorthand",
        arguments: [
            ("background-clip: text", "text", ""),
            ("-webkit-background-clip: text, border-box", "text, border-box", ""),
            ("background: none text", "text", "padding-box"),
            ("background: none text content-box", "text", "content-box"),
            ("background: none text content-box border-box", "", ""),
            ("mask: none text", "", ""),
        ]
    )
    func textBackgroundClip(declaration: String, clip: String, origin: String) {
        let node = Node(tag: "p")
        let style = StyleSheet("p { \(declaration) }", viewportWidth: 800).style(for: node)
        #expect(style["background-clip"] ?? "" == clip)
        #expect(style["background-origin"] ?? "" == origin)
    }

    @Test("Radius axes expand independently and cascade as physical corners")
    func cornerRadiusExpansion() {
        let sheet = StyleSheet(
            """
            p { --curve: 3px 20% 7px / 4px 10px; border-radius: var(--curve);
                border-top-right-radius: 2em;
                border-radius: / 4px; border-radius: 8px /; border-radius: 6px // 1em;
                border-bottom-left-radius: -3px 2px; border-radius: 10% 2 3px }
            """,
            viewportWidth: 320
        )
        let style = sheet.style(for: Node(tag: "p"))
        #expect(style["border-top-left-radius"] == "3px 4px")
        #expect(style["border-top-right-radius"] == "2em")
        #expect(style["border-bottom-right-radius"] == "7px 4px")
        #expect(style["border-bottom-left-radius"] == "20% 10px")

        let logical = StyleSheet(
            """
            div {
                --corner: 6px 8px;
                border-start-start-radius: 5px;
                border-start-end-radius: var(--corner);
                border-end-start-radius: 10% 20%;
                border-end-end-radius: 4px;
                border-start-start-radius: -2px;
                border-end-end-radius: 1px 2px 3px;
            }
            """,
            viewportWidth: 320
        ).style(for: Node(tag: "div"))
        #expect(logical["border-top-left-radius"] == "5px")
        #expect(logical["border-top-right-radius"] == "6px 8px")
        #expect(logical["border-bottom-left-radius"] == "10% 20%")
        #expect(logical["border-bottom-right-radius"] == "4px")

        let resolved = CSSResolvedStyle(
            style: logical,
            viewport: CGSize(width: 320, height: 240),
            rootFontSize: { 16 },
            box: nil
        )
        #expect(resolved.value(for: "border-start-start-radius") == "5px")
        #expect(resolved.value(for: "border-start-end-radius") == "6px 8px")
        #expect(resolved.value(for: "border-end-start-radius") == "10% 20%")
        #expect(resolved.value(for: "border-end-end-radius") == "4px")
        #expect(StyleSheet.supports("border-start-start-radius: 5px"))
        #expect(StyleSheet.supports("border-end-end-radius: 4px 8%"))
        #expect(!StyleSheet.supports("border-start-start-radius: -5px"))
        #expect(!StyleSheet.supports("border-start-end-radius: 1px 2px 3px"))
    }

    @Test("border shorthands supply defaults and reset every side")
    func borderDefaultsAndReset() {
        let node = Node(tag: "div", attributes: ["class": "edge"])
        let sheet = StyleSheet(
            ".edge { border: solid; border-bottom: red solid; border-top: 0; }",
            viewportWidth: 800
        )
        let style = sheet.style(for: node)

        #expect(style["border-left-width"] == "medium")
        #expect(style["border-left-style"] == "solid")
        #expect(style["border-left-color"] == "currentcolor")
        #expect(style["border-bottom-width"] == "medium")
        #expect(style["border-bottom-style"] == "solid")
        #expect(style["border-bottom-color"] == "red")
        #expect(style["border-top-width"] == "0")
        #expect(style["border-top-style"] == "none")
        #expect(style["border-top-color"] == "currentcolor")
    }

    @Test("comments and deeply nested at-rules recover without unbounded recursion")
    func commentsAndNestedRulesRecoverSafely() {
        let nestedOpen = String(repeating: "@media screen {", count: 80)
        let nestedClose = String(repeating: "}", count: 80)
        let node = Node(tag: "div", attributes: ["class": "safe"])
        let sheet = StyleSheet(
            """
            /* } .safe { color: broken } */
            .safe {
                @unknown { color: red }
                color: green;
                --words: left/* { ; } */right;
                content: "/* literal */";
            }
            \(nestedOpen) .safe { color: red; } \(nestedClose)
            """,
            viewportWidth: 800
        )

        let style = sheet.style(for: node)
        #expect(style["color"] == "red")
        #expect(style["--words"] == "left/* { ; } */right")
        #expect(style["content"] == #""/* literal */""#)
    }

    @Test("shorthands accept CSS-wide revert keywords and case-insensitive border widths")
    func shorthandsHandleRevertAndCaseInsensitiveWidths() {
        let node = Node(tag: "div")
        let sheet = StyleSheet(
            """
            div {
                border: THICK solid blue;
                background: red;
                background: revert;
                white-space: pre;
                white-space: revert-layer;
            }
            """,
            viewportWidth: 800
        )

        let style = sheet.style(for: node)
        #expect(style["border-top-width"] == "THICK")
        #expect(style["border-top-style"] == "solid")
        #expect(style["border-top-color"] == "blue")
        #expect(style["background-color"] != "red")
        #expect(style["text-wrap-mode"] != "nowrap")
    }

    @Test("CSS Color 5 relative color syntax resolves channels, alpha, calc, and custom properties")
    func relativeColorSyntax() throws {
        let halfBlue = try #require(parseColor("rgb(from #007ac2 r g b / 0.5)"))
        #expect(abs(halfBlue.x - 0) < 0.002)
        #expect(abs(halfBlue.y - 122 / 255) < 0.002)
        #expect(abs(halfBlue.z - 194 / 255) < 0.002)
        #expect(abs(halfBlue.w - 0.5) < 0.002)

        let nestedRGB = try #require(parseColor("rgb(from rgb(10, 20, 30) r g b / 20%)"))
        #expect(abs(nestedRGB.x - 10 / 255) < 0.002)
        #expect(abs(nestedRGB.y - 20 / 255) < 0.002)
        #expect(abs(nestedRGB.z - 30 / 255) < 0.002)
        #expect(abs(nestedRGB.w - 0.2) < 0.002)

        // Omitting `/ alpha` preserves the origin color's alpha channel.
        let preservedAlpha = try #require(parseColor("rgba(from rgba(10, 20, 30, 0.4) r g b)"))
        #expect(abs(preservedAlpha.w - 0.4) < 0.002)

        let calculatedRGB = try #require(
            parseColor("rgb(from #102030 calc(r + 16) none b / calc(alpha * 0.5))")
        )
        #expect(abs(calculatedRGB.x - 32 / 255) < 0.002)
        #expect(abs(calculatedRGB.y - 0) < 0.002)
        #expect(abs(calculatedRGB.z - 48 / 255) < 0.002)
        #expect(abs(calculatedRGB.w - 0.5) < 0.002)

        let rotatedHSL = try #require(parseColor("hsl(from #ff0000 calc(h + 120) s l / 50%)"))
        #expect(abs(rotatedHSL.x - 0) < 0.002)
        #expect(abs(rotatedHSL.y - 1) < 0.002)
        #expect(abs(rotatedHSL.z - 0) < 0.002)
        #expect(abs(rotatedHSL.w - 0.5) < 0.002)

        let baseOKLCH = try #require(parseColor("#007ac2"))
        let lighterOKLCH = try #require(parseColor("oklch(from #007ac2 calc(l + 0.1) c h / 0.8)"))
        #expect(lighterOKLCH.y > baseOKLCH.y)
        #expect(abs(lighterOKLCH.w - 0.8) < 0.002)

        let sheet = StyleSheet(
            """
            div {
                --brand: #007ac2;
                color: rgb(from var(--brand) r g b / 0.5);
                background-color: hsla(from var(--brand) h s l / 25%);
            }
            """,
            viewportWidth: 800
        )
        let style = sheet.style(for: Node(tag: "div"))
        let resolvedColor = try #require(style["color"].flatMap(parseColor))
        #expect(abs(resolvedColor.z - 194 / 255) < 0.002)
        #expect(abs(resolvedColor.w - 0.5) < 0.002)
        let resolvedBG = try #require(style["background-color"].flatMap(parseColor))
        #expect(abs(resolvedBG.w - 0.25) < 0.002)

        // hwb(from ...) with hue/whiteness/blackness math, alpha override, and achromatic hue = 0.
        let hwbGreen = try #require(
            parseColor("hwb(from #ff0000 calc(h + 120) calc(w + 20) calc(b + 20) / 0.5)")
        )
        #expect(abs(hwbGreen.x - 0.2) < 0.002)
        #expect(abs(hwbGreen.y - 0.8) < 0.002)
        #expect(abs(hwbGreen.z - 0.2) < 0.002)
        #expect(abs(hwbGreen.w - 0.5) < 0.002)
        let hwbGray = try #require(parseColor("hwb(from #808080 h 0 0)"))
        #expect(abs(hwbGray.x - 1) < 0.002)
        #expect(abs(hwbGray.y - 0) < 0.002)
        #expect(abs(hwbGray.z - 0) < 0.002)

        // lab(from ...) and lch(from ...) round-trip and channel math.
        let origin = try #require(parseColor("#336699"))
        let labRoundTrip = try #require(parseColor("lab(from #336699 l a b)"))
        #expect(abs(labRoundTrip.x - origin.x) < 0.005)
        #expect(abs(labRoundTrip.y - origin.y) < 0.005)
        #expect(abs(labRoundTrip.z - origin.z) < 0.005)
        let labLighter = try #require(parseColor("lab(from #336699 calc(l + 15) a b / 0.6)"))
        #expect(labLighter.x > origin.x && labLighter.y > origin.y && abs(labLighter.w - 0.6) < 0.002)
        let labNone = try #require(parseColor("lab(from #336699 l none b)"))
        #expect(labNone.x.isFinite && labNone.y.isFinite && labNone.z.isFinite)

        let lchRoundTrip = try #require(parseColor("lch(from #336699 l c h)"))
        #expect(abs(lchRoundTrip.x - origin.x) < 0.005)
        #expect(abs(lchRoundTrip.y - origin.y) < 0.005)
        #expect(abs(lchRoundTrip.z - origin.z) < 0.005)
        let lchRotated = try #require(parseColor("lch(from #ff0000 l c calc(h + 120) / 75%)"))
        #expect(lchRotated.y > lchRotated.x && abs(lchRotated.w - 0.75) < 0.002)
        let lchGray = try #require(parseColor("lch(from #808080 50 40 h)"))
        #expect(lchGray.x > lchGray.y)

        // color(from <origin> <space> ...) across all 9 predefined color spaces.
        for space in [
            "srgb", "srgb-linear", "display-p3", "a98-rgb", "prophoto-rgb", "rec2020",
        ] {
            let roundTrip = try #require(parseColor("color(from #336699 \(space) r g b)"))
            #expect(abs(roundTrip.x - origin.x) < 0.005, "\(space)")
            #expect(abs(roundTrip.y - origin.y) < 0.005, "\(space)")
            #expect(abs(roundTrip.z - origin.z) < 0.005, "\(space)")
            #expect(StyleSheet.propertyValue("color(from #336699 \(space) r g b)", for: "color") != nil)
        }
        for space in ["xyz", "xyz-d50", "xyz-d65"] {
            let roundTrip = try #require(parseColor("color(from #336699 \(space) x y z)"))
            #expect(abs(roundTrip.x - origin.x) < 0.005, "\(space)")
            #expect(abs(roundTrip.y - origin.y) < 0.005, "\(space)")
            #expect(abs(roundTrip.z - origin.z) < 0.005, "\(space)")
            #expect(StyleSheet.propertyValue("color(from #336699 \(space) x y z)", for: "color") != nil)
        }

        // Channel calc, alpha preservation/override, none, and gradient missing-channel tracking.
        let srgbShift = try #require(
            parseColor("color(from rgba(102, 51, 204, 0.4) srgb calc(r + 0.1) none b)")
        )
        #expect(abs(srgbShift.x - (102.0 / 255.0 + 0.1)) < 0.002)
        #expect(abs(srgbShift.y - 0) < 0.002)
        #expect(abs(srgbShift.z - 204.0 / 255.0) < 0.002)
        #expect(abs(srgbShift.w - 0.4) < 0.002)
        let stop = try #require(
            parseColorStop("color(from #336699 srgb r none b / none)", currentColor: .zero)
        )
        #expect(stop.missing == 0b1010)
        #expect(StyleSheet.propertyValue("hwb(from red h w b)", for: "color") == "hwb(from red h w b)")
        #expect(StyleSheet.propertyValue("lab(from red l a b)", for: "color") == "lab(from red l a b)")
        #expect(StyleSheet.propertyValue("lch(from red l c h)", for: "color") == "lch(from red l c h)")
        #expect(isCSSColor("color(from display-p3-invalid srgb r g b)") == false)
        #expect(isCSSColor("color(from #336699 display-p3 r g b / 0.5)") == true)
        #expect(isCSSColor("color(from currentcolor srgb r g b)") == true)

        // Reject invalid channel keywords and wrong color() `from` ordering.
        for invalid in [
            "hwb(from red r g b)",
            "hwb(from red h s l)",
            "lab(from red r g b)",
            "lab(from red l c h)",
            "lch(from red l a b)",
            "color(from red srgb x y z)",
            "color(from red xyz-d65 r g b)",
            "color(srgb from red r g b)",
            "color(from red unknown r g b)",
        ] {
            #expect(parseColor(invalid) == nil, "\(invalid)")
            #expect(!isCSSColor(invalid), "\(invalid)")
            #expect(StyleSheet.propertyValue(invalid, for: "color") == nil, "\(invalid)")
        }
    }

    @Test("Gradient color interpolation spaces validate and interpolate rectangular and polar colors")
    func gradientColorInterpolationSpaces() throws {
        for valid in [
            "linear-gradient(in oklch, red, blue)",
            "linear-gradient(in hsl longer hue, red, blue)",
            "linear-gradient(to right in hsl shorter hue, red, blue)",
            "linear-gradient(in oklab to right, red, blue)",
            "radial-gradient(in display-p3, red, blue)",
            "radial-gradient(circle at center in oklch, red, blue)",
            "repeating-linear-gradient(in lch increasing hue, red, blue)",
            "repeating-radial-gradient(in xyz-d65, red, blue)",
        ] {
            #expect(StyleSheet.propertyValue(valid, for: "background-image") != nil, "\(valid)")
        }

        for invalid in [
            "linear-gradient(in bogus, red, blue)",
            "linear-gradient(in srgb longer hue, red, blue)",
            "linear-gradient(in oklab increasing hue, red, blue)",
            "linear-gradient(in hsl sideways hue, red, blue)",
            "linear-gradient(in, red, blue)",
            "linear-gradient(in srgb in oklch, red, blue)",
            "radial-gradient(in display-p3 shorter hue, red, blue)",
        ] {
            #expect(StyleSheet.propertyValue(invalid, for: "background-image") == nil, "\(invalid)")
        }

        let red = SIMD4<Float>(1, 0, 0, 1)
        let blue = SIMD4<Float>(0, 0, 1, 1)
        let shorterMid = ColorMixSpace.hsl(.shorter)
            .interpolateGradientStop(red, missingFirst: 0, blue, missingSecond: 0, t: 0.5)
        let longerMid = ColorMixSpace.hsl(.longer)
            .interpolateGradientStop(red, missingFirst: 0, blue, missingSecond: 0, t: 0.5)
        // Shorter 0->240 goes through 300 (magenta); longer goes through 120 (green).
        #expect(shorterMid.x > 0.9 && shorterMid.y < 0.05 && shorterMid.z > 0.9)
        #expect(longerMid.x < 0.05 && longerMid.y > 0.9 && longerMid.z < 0.05)

        // Powerless hue on transparent stop must not poison interpolation with NaN.
        let transparentMid = ColorMixSpace.oklch(.shorter)
            .interpolateGradientStop(.zero, missingFirst: 0, red, missingSecond: 0, t: 0.5)
        #expect(transparentMid.x.isFinite && transparentMid.y.isFinite && transparentMid.z.isFinite)
        #expect(abs(transparentMid.w - 0.5) < 0.01)
    }

    @Test func gradientStopLists() {
        for name in ["background-image", "mask-image"] {
            let fallback = "linear-gradient(red)"
            for value in [
                fallback, "radial-gradient(circle at center, red)", "linear-gradient(to top, red, 20%, blue)",
                "radial-gradient(12px 8px, red 0 1px, blue 2px), none", "linear-gradient(red, blue 10% 20%)",
            ] {
                #expect(StyleSheet.supports("\(name): \(value)"))
            }
            for value in [
                "linear-gradient()", "radial-gradient()", "-webkit-linear-gradient()",
                "linear-gradient(, red)", "radial-gradient(red, )", "repeating-linear-gradient(red,,blue)",
                "linear-gradient(to left)", "radial-gradient(circle)", "linear-gradient(in oklab)",
                "linear-gradient(red, blue), linear-gradient()", "linear-gradient(red, 10%)",
                "linear-gradient(red, 10%, 20%, blue)", "radial-gradient(red 45deg, blue)",
            ] {
                #expect(!StyleSheet.supports("\(name): \(value)"))
                let sheet = StyleSheet("p { \(name): \(fallback); \(name): \(value) }", viewportWidth: 80)
                #expect(sheet.style(for: Node(tag: "p"))[name] == fallback, "\(name): \(value)")
            }
        }
    }

    @Test("Legacy -webkit- prefixed gradient functions validate in background-image")
    func legacyWebKitGradientSyntax() {
        for valid in [
            "-webkit-linear-gradient(top, red, blue)",
            "-webkit-linear-gradient(0deg, red, blue)",
            "-webkit-repeating-linear-gradient(left, red 0, blue 20px)",
            "-webkit-radial-gradient(center, circle contain, red, blue)",
            "-webkit-repeating-radial-gradient(10px 20px, cover, red 0, blue 20px)",
            "-webkit-gradient(linear, left top, right bottom, from(red), color-stop(0.5, green), to(blue))",
            "-webkit-gradient(radial, 20 20, 0, 20 20, 40, from(red), to(blue))",
        ] {
            #expect(StyleSheet.propertyValue(valid, for: "background-image") != nil, "\(valid)")
        }
    }

    @Test("Conic and repeating conic gradients validate syntax and preserve serialization")
    func conicGradientSyntax() {
        for valid in [
            "conic-gradient(red, blue)",
            "conic-gradient(from 45deg, red, blue)",
            "conic-gradient(from -0.25turn, red, blue)",
            "conic-gradient(from 100grad, red, blue)",
            "conic-gradient(from 1.57rad, red, blue)",
            "conic-gradient(at 20% 30%, red, blue)",
            "conic-gradient(at left top, red, blue)",
            "conic-gradient(at right 10px bottom 20px, red, blue)",
            "conic-gradient(from 45deg at 50% 25%, red, blue)",
            "conic-gradient(in oklch, red, blue)",
            "conic-gradient(in hsl longer hue, red, blue)",
            "conic-gradient(from 45deg at center in oklch, red, blue)",
            "conic-gradient(in hsl shorter hue from 90deg at 10px 20px, red, blue)",
            "conic-gradient(from 30deg in display-p3, red, blue)",
            "conic-gradient(in srgb at center, red, blue)",
            "conic-gradient(red 0deg 90deg, blue 90deg 360deg)",
            "conic-gradient(red 0%, 25%, blue 100%)",
            "conic-gradient(red -45deg, blue 45deg)",
            "repeating-conic-gradient(red 0deg 45deg, blue 45deg 90deg)",
            "repeating-conic-gradient(from 10deg at 25% 75% in srgb, red 0%, blue 25%)",
            "CONIC-GRADIENT(FROM 90DEG AT CENTER, RED, BLUE)",
        ] {
            #expect(StyleSheet.propertyValue(valid, for: "background-image") == valid, "\(valid)")
        }

        for invalid in [
            "conic-gradient()",
            "conic-gradient(red)",
            "conic-gradient(from 45deg, red)",
            "conic-gradient(from 45deg, red, blue,)",
            "conic-gradient(from 45, red, blue)",
            "conic-gradient(from 45px, red, blue)",
            "conic-gradient(from bogus, red, blue)",
            "conic-gradient(at, red, blue)",
            "conic-gradient(at bogus, red, blue)",
            "conic-gradient(at center from 45deg, red, blue)",
            "conic-gradient(from 45deg in srgb at center, red, blue)",
            "conic-gradient(in bogus, red, blue)",
            "conic-gradient(in srgb longer hue, red, blue)",
            "conic-gradient(from 45deg extra, red, blue)",
            "conic-gradient(red 0px, blue 100px)",
            "conic-gradient(red, 50%)",
            "conic-gradient(red, 25%, 50%, blue)",
            "repeating-conic-gradient(red)",
        ] {
            #expect(StyleSheet.propertyValue(invalid, for: "background-image") == nil, "\(invalid)")
        }
    }

    @Test("container shorthand expands container-name and container-type and validates values")
    func containerShorthandExpansion() {
        let sheet = StyleSheet(
            """
            .a { container: card / inline-size; }
            .b { container: outer inner / size; }
            .c { container: sidebar; }
            .d { container: / size; container-type: invalid; }
            """,
            viewportWidth: 800
        )
        let aStyle = sheet.style(for: Node(tag: "div", attributes: ["class": "a"]))
        #expect(aStyle["container-name"] == "card")
        #expect(aStyle["container-type"] == "inline-size")

        let bStyle = sheet.style(for: Node(tag: "div", attributes: ["class": "b"]))
        #expect(bStyle["container-name"] == "outer inner")
        #expect(bStyle["container-type"] == "size")

        let cStyle = sheet.style(for: Node(tag: "div", attributes: ["class": "c"]))
        #expect(cStyle["container-name"] == "sidebar")
        #expect(cStyle["container-type"] == "normal")

        let dStyle = sheet.style(for: Node(tag: "div", attributes: ["class": "d"]))
        #expect(dStyle["container-name"] == nil)
        #expect(dStyle["container-type"] == nil)

        #expect(StyleSheet.supports("container: card / inline-size"))
        #expect(StyleSheet.supports("container-type: size"))
        #expect(!StyleSheet.supports("container-type: invalid"))
    }

    @Test func invalidScrollAndPaintValuesKeepThePreviousDeclaration() {
        for (name, valid, invalid) in [
            ("scroll-snap-type", "x mandatory", ["none mandatory", "x wrong", "mandatory", "block x"]),
            ("scroll-snap-align", "start end", ["x", "center top", "start end center"]),
            ("scroll-snap-stop", "always", ["sometimes", "normal always"]),
            ("overflow-anchor", "none", ["false", "auto none"]),
            ("accent-color", "red", ["junk", "auto red"]),
            ("outline-style", "auto", ["hidden", "solid none"]),
            (
                "box-shadow", "inset 1px 2px 3px -1px red",
                [
                    "wrong", "1px", "0 0 -1px", "1px red 2px", "0 0, wrong", "0 0,", "inset 1% 0",
                ]
            ),
        ] {
            #expect(StyleSheet.supports("\(name): \(valid)"))
            let bad = invalid.map { "\(name): \($0)" }
            for declaration in bad {
                #expect(!StyleSheet.supports(declaration), "\(declaration)")
            }
            let sheet = StyleSheet(
                "b { \(name): \(valid); \(bad.joined(separator: ";")) }",
                viewportWidth: 320
            )
            #expect(sheet.style(for: Node(tag: "b"))[name] == valid)
        }
        for declaration in [
            "outline: hidden 2px red", "box-shadow: red 0 0 blue", "box-shadow: inset 1px 1px inset",
        ] {
            #expect(!StyleSheet.supports(declaration), "\(declaration)")
        }
        for declaration in [
            "scroll-snap-type: inline", "scroll-snap-align: none center", "scroll-snap-stop: normal",
            "overflow-anchor: auto", "accent-color: currentColor", "accent-color: auto", "accent-color: #acf",
            "box-shadow: 0 0, blue 1em 2px inset", "box-shadow: 0 calc(3px + 1em) rgb(0 0 0 / 40%)",
            "box-shadow: var(--shadow)", "box-shadow: 0 0 calc(-1px)", "outline: 1px dotted green",
            "scroll-snap-type: pair mandatory", "scroll-snap-type: pair proximity",
        ] {
            #expect(StyleSheet.supports(declaration), "\(declaration)")
        }
    }

    @Test("Sticky, backdrop and scroll offset declarations accept only valid values")
    func scrollPropertyValues() {
        for declaration in [
            "position: sticky", "position: STICKY", "backdrop-filter: blur(2px) saturate(150%)",
            "backdrop-filter: none", "overscroll-behavior: contain none", "overscroll-behavior-inline: auto",
            "scroll-margin: -1px 0 2em calc(1px + 1em)", "scroll-margin-inline: 1px 2px",
            "scroll-padding: auto 10% 0 4px", "scroll-padding-block-start: 5px",
        ] {
            #expect(StyleSheet.supports(declaration), "\(declaration)")
        }
        for declaration in [
            "position: bogus", "position: -webkit-sticky", "backdrop-filter: 2px",
            "backdrop-filter: blur(-1px)",
            "overscroll-behavior: contain none auto", "overscroll-behavior-x: contain none",
            "overscroll-behavior: scroll", "scroll-margin: auto", "scroll-margin: 10%", "scroll-margin: 4",
            "scroll-padding: -1px", "scroll-padding-top: 1px 2px",
        ] {
            #expect(!StyleSheet.supports(declaration), "\(declaration)")
        }
        let style = StyleSheet(
            "a { scroll-margin: 1px 2px 3px; scroll-margin-block: 4px; overscroll-behavior: contain none; "
                + "scroll-snap-type: PAIR proximity; scroll-snap-align: END end; scroll-snap-stop: ALWAYS }",
            viewportWidth: 800
        ).style(for: Node(tag: "a"))
        #expect(
            ["top", "right", "bottom", "left"].map { style["scroll-margin-\($0)"] } == [
                "4px", "2px", "4px", "2px",
            ]
        )
        #expect(style["overscroll-behavior-x"] == "contain")
        #expect(style["overscroll-behavior-y"] == "none")
        #expect(style["scroll-snap-type"] == "pair")
        #expect(style["scroll-snap-align"] == "end")
        #expect(style["scroll-snap-stop"] == "always")
    }

    @Test("flex-flow and -webkit-flex-flow expand, reset defaults, reject invalid values, and defer var()")
    func flexFlowShorthandExpansion() {
        let sheet = StyleSheet(
            """
            .col { flex-direction: row-reverse; flex-wrap: wrap; flex-flow: column; }
            .wrap { flex-direction: column-reverse; flex-wrap: nowrap; flex-flow: wrap; }
            .both { flex-flow: column-reverse wrap; }
            .reordered { flex-flow: wrap-reverse row; }
            .upper { flex-flow: ROW-REVERSE WRAP; }
            .webkit { flex-direction: row-reverse; flex-wrap: wrap; -webkit-flex-flow: column; }
            .invalid {
                flex-flow: column wrap;
                flex-flow: row column;
                flex-flow: wrap nowrap;
                flex-flow: column wrap extra;
                flex-flow: unknown;
                flex-flow: row / wrap;
                flex-flow: ;
            }
            .var-single { --flow: column-reverse wrap; flex-direction: row; flex-wrap: nowrap; flex-flow: var(--flow); }
            .var-partial { --dir: column; flex-flow: var(--dir) wrap-reverse; }
            .wide-parent { flex-direction: column; flex-wrap: wrap; }
            .wide-inherit { flex-direction: row-reverse; flex-wrap: nowrap; flex-flow: inherit; }
            .wide-initial { flex-direction: column; flex-wrap: wrap; flex-flow: initial; }
            .wide-unset { flex-direction: column; flex-wrap: wrap; flex-flow: unset; }
            .wide-revert { flex-direction: column; flex-wrap: wrap; flex-flow: revert; }
            .wide-revert-layer { flex-direction: column; flex-wrap: wrap; flex-flow: revert-layer; }
            """,
            viewportWidth: 800
        )

        func style(for className: String, inheriting parent: ComputedStyle = [:]) -> ComputedStyle {
            let node = Node(tag: "div", attributes: ["class": className])
            return sheet.style(for: node, inheriting: parent)
        }

        let col = style(for: "col")
        #expect(col["flex-direction"] == "column")
        #expect(col["flex-wrap"] == "nowrap")

        let wrap = style(for: "wrap")
        #expect(wrap["flex-direction"] == "row")
        #expect(wrap["flex-wrap"] == "wrap")

        let both = style(for: "both")
        #expect(both["flex-direction"] == "column-reverse")
        #expect(both["flex-wrap"] == "wrap")

        let reordered = style(for: "reordered")
        #expect(reordered["flex-direction"] == "row")
        #expect(reordered["flex-wrap"] == "wrap-reverse")

        let upper = style(for: "upper")
        #expect(upper["flex-direction"] == "row-reverse")
        #expect(upper["flex-wrap"] == "wrap")

        let webkit = style(for: "webkit")
        #expect(webkit["flex-direction"] == "column")
        #expect(webkit["flex-wrap"] == "nowrap")

        let invalid = style(for: "invalid")
        #expect(invalid["flex-direction"] == "column")
        #expect(invalid["flex-wrap"] == "wrap")

        let varSingle = style(for: "var-single")
        #expect(varSingle["flex-direction"] == "column-reverse")
        #expect(varSingle["flex-wrap"] == "wrap")

        let varPartial = style(for: "var-partial")
        #expect(varPartial["flex-direction"] == "column")
        #expect(varPartial["flex-wrap"] == "wrap-reverse")

        let parentStyle = style(for: "wide-parent")
        let wideInherit = style(for: "wide-inherit", inheriting: parentStyle)
        #expect(wideInherit["flex-direction"] == "column")
        #expect(wideInherit["flex-wrap"] == "wrap")

        for cls in ["wide-initial", "wide-unset", "wide-revert", "wide-revert-layer"] {
            let resolved = style(for: cls)
            #expect(resolved["flex-direction"] != "column")
            #expect(resolved["flex-wrap"] != "wrap")
        }
    }

    @Test("cursor validates UI keywords and image fallback lists")
    func cursorValidation() {
        let keywords = [
            "auto", "default", "none", "context-menu", "help", "pointer", "progress", "wait",
            "cell", "crosshair", "text", "vertical-text", "alias", "copy", "move", "no-drop",
            "not-allowed", "grab", "grabbing", "e-resize", "n-resize", "ne-resize", "nw-resize",
            "s-resize", "se-resize", "sw-resize", "w-resize", "ew-resize", "ns-resize",
            "nesw-resize", "nwse-resize", "col-resize", "row-resize", "all-scroll", "zoom-in",
            "zoom-out",
        ]
        for keyword in keywords {
            let node = Node(tag: "div")
            let sheet = StyleSheet("div { cursor: \(keyword); }", viewportWidth: 800)
            #expect(sheet.style(for: node)["cursor"] == keyword)
        }

        let node = Node(tag: "div")
        let fallback = StyleSheet(
            #"div { cursor: url("a.cur") 4 8, POINTER; }"#,
            viewportWidth: 800
        )
        #expect(fallback.style(for: node)["cursor"] == #"url("a.cur") 4 8, POINTER"#)
        #expect(
            CSSParser.normalizedValue(#"url("a.cur") 4 8, POINTER"#, for: "cursor")
                == #"url("a.cur") 4 8, pointer"#
        )

        let invalid = StyleSheet(
            "div { cursor: pointer; cursor: invalid-cursor; cursor: url(a.cur); }",
            viewportWidth: 800
        )
        #expect(invalid.style(for: node)["cursor"] == "pointer")

        let rejected = StyleSheet("div { cursor: invalid-cursor; }", viewportWidth: 800)
        #expect(rejected.style(for: node)["cursor"] == nil)

        let variable = StyleSheet("div { cursor: var(--c, help); }", viewportWidth: 800)
        #expect(variable.style(for: node)["cursor"] == "help")

        for bad in [
            "url(a.cur) garbage, auto",
            "url(a.cur) 1, auto",
            "url(a.cur) 1 2 3, auto",
            "url(a.cur, auto",
            "auto,",
            "url(a.cur) 1px 2px, auto",
        ] {
            #expect(CSSParser.normalizedValue(bad, for: "cursor") == nil)
        }

        let parent = Node(tag: "div")
        let child = Node(tag: "span")
        parent.append(child)
        let shadowSheet = StyleSheet("div { text-shadow: 1px 2px black; }", viewportWidth: 800)
        let parentStyle = shadowSheet.style(for: parent)
        #expect(shadowSheet.style(for: child, inheriting: parentStyle)["text-shadow"] == "1px 2px black")
    }

    @Test(
        arguments: [
            ("none", "outside", "none", "none"),
            ("inside", "inside", "none", "disc"),
            ("none url(a.png)", "outside", #"url("a.png")"#, "none"),
            ("none none", "outside", "none", "none"),
            ("'- ' inside", "inside", "none", #""- ""#),
            ("LOWER-Roman", "outside", "none", "lower-roman"),
            ("Custom", "outside", "none", "Custom"),
            ("none square none", "", "", ""),
            ("inside outside", "", "", ""),
            ("4px", "", "", ""),
        ]
    )
    func listStyle(value: String, position: String, image: String, type: String) {
        let style = StyleSheet("p { list-style: \(value) }", viewportWidth: 800).style(for: Node(tag: "p"))
        #expect(style["list-style-position"] ?? "" == position)
        #expect(style["list-style-image"] ?? "" == image)
        #expect(style["list-style-type"] ?? "" == type)
    }

    @Test(
        arguments: [
            ("counter-reset", "a b 2", "a 0 b 2"),
            ("counter-increment", "a b -2", "a 1 b -2"),
            ("counter-set", "NONE", "none"),
            ("counter-reset", "reversed( a ) b", "reversed(a) b 0"),
            ("counter-increment", "reversed(a)", nil),
            ("counter-reset", "3", nil),
            ("counter-reset", "none a", nil),
            ("counter-reset", "a 1.5", nil),
        ] as [(String, String, String?)]
    )
    func counterChanges(property: String, value: String, expected: String?) {
        #expect(CSSParser.normalizedValue(value, for: property) == expected)
    }

    @Test(
        arguments: [
            ("decimal", -5, "-5"), ("decimal-leading-zero", 7, "07"), ("decimal-leading-zero", -7, "-7"),
            ("lower-alpha", 26, "z"), ("lower-alpha", 27, "aa"), ("lower-alpha", 703, "aaa"),
            ("lower-alpha", 0, "0"), ("upper-roman", 1994, "MCMXCIV"), ("upper-roman", 4000, "4000"),
            ("lower-greek", 24, "\u{3C9}"), ("arabic-indic", 10, "\u{661}\u{660}"),
            ("georgian", 11, "\u{10D8}\u{10D0}"), ("hebrew", 15, "\u{5D8}\u{5D5}"),
            ("unknown", 3, "3"),
        ]
    )
    func predefinedCounterStyles(name: String, value: Int, expected: String) {
        #expect(CounterStyle.text(for: value, in: name) == expected)
    }

    @Test("CSSOM §6.7.2 shorthand expansion, shortest quads, and mixed priorities")
    func shorthandExpansionAndShortestSerialization() {
        let quad = StyleSheet.inlineStyle("margin: 1px 2px 1px 2px; inset: 0;")
        #expect(quad.value(for: "margin") == "1px 2px")
        #expect(quad.value(for: "margin-top") == "1px")
        #expect(quad.value(for: "margin-right") == "2px")
        #expect(quad.value(for: "inset") == "0px")
        #expect(quad.value(for: "top") == "0px")
        #expect(quad.cssText == "margin: 1px 2px; inset: 0px;")

        let updated = StyleSheet.inlineStyle("")
            .setting(property: "margin", value: "1px", important: false)
            .setting(property: "margin-top", value: "2px", important: false)
        #expect(updated.value(for: "margin-top") == "2px")
        #expect(updated.value(for: "margin-right") == "1px")
        #expect(updated.value(for: "margin") == "2px 1px 1px")
        #expect(updated.cssText == "margin: 2px 1px 1px;")

        let mixed = StyleSheet.inlineStyle("margin: 1px; margin-top: 2px !important;")
        #expect(mixed.value(for: "margin") == "")
        #expect(mixed.priority(for: "margin") == "")
        #expect(mixed.priority(for: "margin-top") == "important")
        #expect(
            mixed.cssText
                == "margin-top: 2px !important; margin-right: 1px; margin-bottom: 1px; margin-left: 1px;"
        )

        let pending = StyleSheet.inlineStyle("margin: var(--space);")
        #expect(pending.value(for: "margin") == "var(--space)")
        #expect(pending.value(for: "margin-top") == "")
        #expect(pending.cssText == "margin: var(--space);")

        let partialPending = pending.setting(property: "margin-top", value: "4px", important: false)
        #expect(partialPending.value(for: "margin") == "")
        #expect(partialPending.value(for: "margin-top") == "4px")
        #expect(partialPending.value(for: "margin-right") == "")
        #expect(partialPending.cssText == "margin-top: 4px;")

        let removed = quad.removing(property: "margin")
        #expect(removed.value(for: "margin") == "")
        #expect(removed.value(for: "margin-top") == "")
        #expect(removed.cssText == "inset: 0px;")
    }

    @Test("CSSOM §6.7.2 specified calc, URL/font quoting, colors, and motion shorthands")
    func specifiedValueNormalization() {
        #expect(StyleSheet.propertyValue("calc(1px + 2px)", for: "width") == "calc(3px)")
        #expect(StyleSheet.propertyValue("calc(100% - 20px + 10px)", for: "width") == "calc(100% - 10px)")
        #expect(StyleSheet.propertyValue("calc(1em + 2em)", for: "width") == "calc(3em)")
        #expect(StyleSheet.propertyValue("calc(1em + 2px)", for: "width") == "calc(1em + 2px)")

        #expect(StyleSheet.propertyValue("url(a.png)", for: "background-image") == #"url("a.png")"#)
        #expect(StyleSheet.propertyValue("url(a.png), pointer", for: "cursor") == #"url("a.png"), pointer"#)
        #expect(StyleSheet.propertyValue("url(a.png)", for: "list-style-image") == #"url("a.png")"#)

        #expect(
            StyleSheet.propertyValue("'Times New Roman', Arial, SERIF", for: "font-family")
                == #""Times New Roman", Arial, serif"#
        )
        #expect(
            StyleSheet.propertyValue("Times New Roman, sans-serif", for: "font-family")
                == #""Times New Roman", sans-serif"#
        )

        let font = StyleSheet.inlineStyle("font: 12px/1.5 'Open Sans', sans-serif;")
        #expect(font.value(for: "font") == #"12px / 1.5 "Open Sans", sans-serif"#)
        #expect(font.value(for: "font-size") == "12px")
        #expect(font.value(for: "line-height") == "1.5")
        #expect(font.cssText == #"font: 12px / 1.5 "Open Sans", sans-serif;"#)

        #expect(
            StyleSheet.propertyValue("color-mix(in srgb, red 50%, blue)", for: "color")
                == "color-mix(in srgb, red, blue)"
        )
        #expect(
            StyleSheet.propertyValue("color-mix(in oklab, #ff0000 30%, blue 70%)", for: "color")
                == "color-mix(in oklab, rgb(255, 0, 0) 30%, blue)"
        )
        #expect(
            StyleSheet.propertyValue("color-mix(red, blue)", for: "color")
                == "color-mix(in oklab, red, blue)"
        )
        #expect(
            StyleSheet.propertyValue("color-mix(in oklch shorter hue, red, blue)", for: "color")
                == "color-mix(in oklch, red, blue)"
        )
        #expect(
            StyleSheet.propertyValue("color-mix(in oklch longer hue, red, blue)", for: "color")
                == "color-mix(in oklch longer hue, red, blue)"
        )
        #expect(
            StyleSheet.propertyValue("color-mix(in xyz, red, blue)", for: "color")
                == "color-mix(in xyz-d65, red, blue)"
        )
        #expect(StyleSheet.supports("color: color-mix(in display-p3, red, blue)"))
        #expect(StyleSheet.supports("color: color-mix(in hsl increasing hue, red, blue)"))
        #expect(StyleSheet.supports("color: color-mix(red, blue)"))
        #expect(!StyleSheet.supports("color: color-mix(in srgb longer hue, red, blue)"))
        #expect(!StyleSheet.supports("color: color-mix(in lab shorter hue, red, blue)"))
        #expect(
            StyleSheet.propertyValue("color(display-p3 1 0.5 0)", for: "color")
                == "color(display-p3 1 0.5 0)"
        )
        #expect(
            StyleSheet.propertyValue("color(display-p3 100% 50% 0% / 50%)", for: "color")
                == "color(display-p3 1 0.5 0 / 0.5)"
        )
        #expect(
            StyleSheet.propertyValue("color(xyz 0.5 0.5 0.5)", for: "color")
                == "color(xyz-d65 0.5 0.5 0.5)"
        )
        #expect(parseColor("color(display-p3 1 0 0)") != nil)
        #expect(parseColor("color(rec2020 0.5 0.5 0.5)") != nil)
        #expect(parseColor("color(unknown-space 1 0 0)") == nil)

        let motion = StyleSheet.inlineStyle("transition: 1s; animation: 1s k infinite;")
        #expect(motion.value(for: "transition") == "1s")
        #expect(motion.value(for: "transition-duration") == "1s")
        #expect(motion.value(for: "animation") == "1s infinite k")
        #expect(motion.value(for: "animation-name") == "k")
        #expect(motion.cssText == "transition: 1s; animation: 1s infinite k;")
    }

    @Test("multi-column shorthands and longhands expand and validate")
    func multiColumnDeclarations() {
        let cols = StyleSheet.inlineStyle("columns: 3 120px;")
        #expect(cols.value(for: "column-width") == "120px")
        #expect(cols.value(for: "column-count") == "3")
        #expect(cols.value(for: "columns") == "120px 3")

        let countOnly = StyleSheet.inlineStyle("columns: 2;")
        #expect(countOnly.value(for: "column-width") == "auto")
        #expect(countOnly.value(for: "column-count") == "2")

        let rule = StyleSheet.inlineStyle("column-rule: 2px solid red;")
        #expect(rule.value(for: "column-rule-width") == "2px")
        #expect(rule.value(for: "column-rule-style") == "solid")
        #expect(rule.value(for: "column-rule-color") == "red")

        #expect(StyleSheet.propertyValue("auto", for: "column-width") == "auto")
        #expect(StyleSheet.propertyValue("10em", for: "column-width") == "10em")
        #expect(StyleSheet.propertyValue("-5px", for: "column-width") == nil)
        #expect(StyleSheet.propertyValue("2", for: "column-count") == "2")
        #expect(StyleSheet.propertyValue("0", for: "column-count") == nil)
        #expect(StyleSheet.propertyValue("balance", for: "column-fill") == "balance")
        #expect(StyleSheet.propertyValue("auto", for: "column-fill") == "auto")
        #expect(StyleSheet.propertyValue("bogus", for: "column-fill") == nil)
        #expect(StyleSheet.propertyValue("all", for: "column-span") == "all")
        #expect(StyleSheet.propertyValue("none", for: "column-span") == "none")
        #expect(StyleSheet.propertyValue("avoid-column", for: "break-inside") == "avoid-column")
        #expect(StyleSheet.propertyValue("column", for: "break-before") == "column")
        #expect(StyleSheet.propertyValue("column", for: "break-after") == "column")
        #expect(StyleSheet.propertyValue("dashed", for: "column-rule-style") == "dashed")
        #expect(StyleSheet.propertyValue("invalid", for: "column-rule-style") == nil)
        #expect(StyleSheet.propertyValue("1 2 3", for: "columns") == nil)
        #expect(StyleSheet.propertyValue("2 3", for: "columns") == nil)

        // column-rule-width resolves to 0px when style is none or hidden.
        let hiddenStyle = StyleSheet("div { column-rule: 4px none red; }", viewportWidth: 400)
            .style(for: Node(tag: "div"))
        let hiddenRule = CSSResolvedStyle(
            style: hiddenStyle,
            viewport: CGSize(width: 400, height: 300),
            rootFontSize: { 16 },
            box: nil
        )
        #expect(hiddenRule.value(for: "column-rule-width") == "0px")
    }

    @Test func intrinsicSizeKeywordsValidateAcrossSizingProperties() {
        let keywords = [
            "min-content", "max-content", "fit-content", "fit-content(120px)", "fit-content(50%)",
            "fit-content(calc(10px + 20%))", "stretch",
            "-webkit-fill-available", "-webkit-fit-content", "-webkit-min-content", "-webkit-max-content",
            "-moz-fit-content", "-moz-available", "-moz-min-content", "-moz-max-content",
        ]
        for property in [
            "width", "min-width", "max-width", "height", "min-height", "max-height",
            "inline-size", "min-inline-size", "max-inline-size", "block-size", "min-block-size",
            "max-block-size",
        ] {
            for keyword in keywords {
                #expect(StyleSheet.supports("\(property): \(keyword)"), "\(property): \(keyword)")
            }
        }
        // Invalid fit-content() arguments and non-sizing properties must be rejected.
        for invalid in [
            "width: fit-content()",
            "width: fit-content(-10px)",
            "width: fit-content(auto)",
            "width: fit-content(10px 20px)",
            "width: fit-content(120)",
            "width: fit-content(10px) extra",
            "margin-top: min-content",
            "padding-left: -webkit-fill-available",
            "top: fit-content",
        ] {
            #expect(!StyleSheet.supports(invalid), "\(invalid)")
        }
    }

    @Test("flex-basis and flex shorthand accept intrinsic sizing keywords and reject invalid values")
    func flexBasisIntrinsicKeywords() {
        for valid in [
            "auto", "content", "min-content", "max-content", "fit-content",
            "fit-content(120px)", "fit-content(50%)", "fit-content(calc(10px + 20px))",
            "0", "20px", "25%",
        ] {
            #expect(StyleSheet.supports("flex-basis: \(valid)"))
        }
        for invalid in [
            "-10px", "10", "fit-content(-5px)", "fit-content(auto)", "fit-content()",
            "fit-content(10px 20px)", "bogus",
        ] {
            #expect(!StyleSheet.supports("flex-basis: \(invalid)"))
        }
        #expect(StyleSheet.propertyValue("0", for: "flex-basis") == "0px")
        #expect(StyleSheet.propertyValue("MAX-CONTENT", for: "flex-basis") == "max-content")
        #expect(StyleSheet.propertyValue("FIT-CONTENT(120PX)", for: "flex-basis") == "fit-content(120px)")

        func expanded(_ value: String) -> [String] {
            CSSParser.flexLonghands(value).map(\.value)
        }
        #expect(expanded("0 0 min-content") == ["0", "0", "min-content"])
        #expect(expanded("max-content") == ["1", "1", "max-content"])
        #expect(expanded("0 1 fit-content") == ["0", "1", "fit-content"])
        #expect(expanded("1 0 fit-content(80px)") == ["1", "0", "fit-content(80px)"])
        #expect(expanded("content") == ["1", "1", "content"])
        #expect(expanded("1 0 inherit").isEmpty)
        #expect(expanded("1 0 fit-content(-5px)").isEmpty)
    }

    @Test("display accepts CSS Display 3 two-value and list-item combinations and rejects invalid pairs")
    func twoValueDisplaySyntax() {
        let valid: [(String, String)] = [
            ("block flow", "block"),
            ("flow block", "block"),
            ("flow", "block"),
            ("inline flow", "inline"),
            ("flow inline", "inline"),
            ("block flow-root", "flow-root"),
            ("flow-root block", "flow-root"),
            ("inline flow-root", "inline-block"),
            ("flow-root inline", "inline-block"),
            ("block flex", "flex"),
            ("flex block", "flex"),
            ("inline flex", "inline-flex"),
            ("FLEX INLINE", "inline-flex"),
            ("block grid", "grid"),
            ("grid block", "grid"),
            ("inline grid", "inline-grid"),
            ("grid inline", "inline-grid"),
            ("block table", "table"),
            ("table block", "table"),
            ("inline table", "inline-table"),
            ("table inline", "inline-table"),
            ("ruby", "ruby"),
            ("ruby-text", "ruby-text"),
            ("inline ruby", "ruby"),
            ("RUBY INLINE", "ruby"),
            ("block ruby", "block ruby"),
            ("RUBY BLOCK", "block ruby"),
            ("list-item", "list-item"),
            ("block list-item", "list-item"),
            ("list-item flow block", "list-item"),
            ("inline list-item", "inline list-item"),
            ("flow list-item inline", "inline list-item"),
            ("flow-root list-item", "flow-root list-item"),
            ("block flow-root list-item", "flow-root list-item"),
            ("inline flow-root list-item", "inline flow-root list-item"),
            ("list-item flow-root inline", "inline flow-root list-item"),
            ("none", "none"),
            ("contents", "contents"),
            ("-webkit-box", "-webkit-box"),
            ("-webkit-inline-box", "-webkit-inline-box"),
            ("table-row-group", "table-row-group"),
        ]
        for (input, expected) in valid {
            #expect(StyleSheet.propertyValue(input, for: "display") == expected, "\(input)")
            #expect(StyleSheet.supports("display: \(input)"), "supports \(input)")
        }

        for invalid in [
            "flex grid", "inline inline", "block block", "flow flex", "flex table",
            "inline-block flex", "block inline-flex", "inline-flex list-item",
            "flex list-item", "grid list-item", "table list-item",
            "none block", "contents inline", "table-row block", "block none",
            "ruby flex", "inline ruby-text", "ruby list-item", "ruby-annotation",
            "list-item list-item", "block flow list-item flex", "bogus",
        ] {
            #expect(StyleSheet.propertyValue(invalid, for: "display") == nil, "\(invalid)")
            #expect(!StyleSheet.supports("display: \(invalid)"), "rejects \(invalid)")
        }

        // Invalid display declarations in stylesheets must be dropped at parse time so earlier rules win.
        let sheet = StyleSheet(
            ".a { display: flex; display: flex grid; } .b { display: table inline; }",
            viewportWidth: 320
        )
        #expect(sheet.style(for: Node(tag: "div", attributes: ["class": "a"]))["display"] == "flex")
        #expect(sheet.style(for: Node(tag: "div", attributes: ["class": "b"]))["display"] == "inline-table")
    }

    @Test func typedAttributesDistinguishInvalidSyntaxFromMissingValues() {
        let sheet = StyleSheet(
            """
            div { width: 9px; width: attr(-1 px, 4px);
                color: red; color: attr(data-ink type(<color>));
                height: attr(data-length type(<length>), 3px);
                padding-top: attr(data-value unknown, 5px);
                margin-top: attr(data-offset px, var(--gap)); --gap: 8px }
            """,
            viewportWidth: 320
        )
        let node = Node(tag: "div", attributes: ["data-length": "2e1px", "data-value": "7"])
        let style = sheet.style(for: node, inheriting: ["color": "blue"])
        #expect(style["width"] == "9px")
        #expect(style["color"] == "blue")
        #expect(style["height"] == "20px")
        #expect(style["padding-top"] == "5px")
        #expect(style["margin-top"] == "8px")
        for value in ["attr(-1 px, 4px)", "attr(data-x type(<url>))", "attr(data-x type(<bogus>))"] {
            #expect(!StyleSheet.supports("width: \(value)"))
        }
    }

    @Test func contentRejectsMalformedListsBeforeCascading() {
        for value in [
            "normal", "none", #""text" / "description""#, #"attr(data-label, "text")"#,
            "attr(data-size type(<number>), 3)", "open-quote counter(level) close-quote",
            #"url("icon.svg") / "icon""#, "url(#symbol)", #"url("") / "fallback""#, "var(--label)",
        ] {
            #expect(StyleSheet.supports("content: \(value)"))
        }
        for value in [
            "unknown", #"invalid("text")"#, #""text" invalid"#, #""text" /"#,
            #""text" / open-quote"#, #""text" / "alt" / "extra""#, "counter()", "counters(level)",
            "none open-quote", "url(bad space)",
        ] {
            #expect(!StyleSheet.supports("content: \(value)"))
        }
        let sheet = StyleSheet(#"b { content: "kept"; content: unknown }"#, viewportWidth: 320)
        #expect(sheet.style(for: Node(tag: "b"))["content"] == #""kept""#)
    }

    @Test func objectViewBoxRequiresARectangularShape() {
        for value in ["none", "inset(2% round 4px)", "rect(auto 30px 50% 2px)", "xywh(0 5% 20px 9px)"] {
            #expect(StyleSheet.supports("object-view-box: \(value)"))
        }
        for value in [
            "invalid", "circle(3px)", "rect(1px 2px)", "xywh(0 0 -2px 3px)", "inset(2px) border-box",
        ] {
            #expect(!StyleSheet.supports("object-view-box: \(value)"))
        }
        let sheet = StyleSheet(
            "img { object-view-box: inset(6px); object-view-box: circle(2px) }",
            viewportWidth: 400
        )
        #expect(sheet.style(for: Node(tag: "img"))["object-view-box"] == "inset(6px)")
    }

    @Test func imageOrientationValidationAndInheritance() {
        #expect(StyleSheet.supports("image-orientation: from-image"))
        #expect(StyleSheet.supports("image-orientation: none"))
        #expect(!StyleSheet.supports("image-orientation: 90deg"))

        let sheet = StyleSheet(
            """
            .parent { image-orientation: none; }
            .override { image-orientation: from-image; }
            .invalid { image-orientation: 90deg; }
            """,
            viewportWidth: 800
        )
        let parentStyle = sheet.style(for: Node(tag: "div", attributes: ["class": "parent"]))
        #expect(parentStyle["image-orientation"] == "none")
        let childStyle = sheet.style(for: Node(tag: "img"), inheriting: parentStyle)
        #expect(childStyle["image-orientation"] == "none")
        let overrideStyle = sheet.style(
            for: Node(tag: "img", attributes: ["class": "override"]),
            inheriting: parentStyle
        )
        #expect(overrideStyle["image-orientation"] == "from-image")
        let invalidStyle = sheet.style(for: Node(tag: "img", attributes: ["class": "invalid"]))
        #expect(invalidStyle["image-orientation"] == nil)
    }

    @Test func fieldSizingValidatesAndDefaultsToFixed() {
        #expect(StyleSheet.propertyValue("fixed", for: "field-sizing") == "fixed")
        #expect(StyleSheet.propertyValue("content", for: "field-sizing") == "content")
        #expect(StyleSheet.propertyValue("CONTENT", for: "field-sizing") == "content")
        #expect(StyleSheet.propertyValue("auto", for: "field-sizing") == nil)
        #expect(StyleSheet.supports("field-sizing: content"))
        #expect(!StyleSheet.supports("field-sizing: auto"))
        let resolved = CSSResolvedStyle(
            style: [:],
            viewport: CGSize(width: 320, height: 240),
            rootFontSize: { 16 },
            box: nil
        )
        #expect(resolved.value(for: "field-sizing") == "fixed")
    }

    @Test func initialLetterRejectsInvalidSizeSinkAndAlignment() {
        for value in ["normal", "1", "2.5 +2", "3 drop", "2 RAISE", "drop 3", "calc(2 + 1)"] {
            #expect(StyleSheet.supports("initial-letter: \(value)"))
        }
        for value in ["0", ".9", "3px", "normal 1", "2 0", "2 -1", "2 1.0", "3 1e1", "2 2 drop"] {
            #expect(!StyleSheet.supports("initial-letter: \(value)"))
        }
        for value in ["alphabetic", "ideographic", "hanging", "border-box"] {
            #expect(StyleSheet.supports("initial-letter-align: \(value)"))
        }
        #expect(!StyleSheet.supports("initial-letter-align: hanging alphabetic"))
        #expect(StyleSheet.supports("initial-letter-align: leading hanging"))
        #expect(!StyleSheet.supports("initial-letter-align: leading border-box"))
        #expect(!StyleSheet.supports("initial-letter-align: bogus"))

        let style = StyleSheet(
            """
            p { --cap: RAISE 3; initial-letter: var(--cap); initial-letter: 2 0;
                initial-letter-align: hanging; initial-letter-align: bogus }
            """,
            viewportWidth: 320
        ).style(for: Node(tag: "p"))
        #expect(style["initial-letter"] == "3 raise")
        #expect(style["initial-letter-align"] == "hanging")
    }

    @Test func textStrokeRequiresOneNonnegativeLineWidthAtMost() {
        for width in ["0", "2px", ".5em", "thin", "medium", "thick", "calc(-1px)"] {
            #expect(StyleSheet.supports("-webkit-text-stroke-width: \(width)"))
            #expect(StyleSheet.supports("-webkit-text-stroke: currentColor \(width)"))
        }
        for width in ["-1px", "3", "2%", "1s", "1bad", "1px thin"] {
            #expect(!StyleSheet.supports("-webkit-text-stroke-width: \(width)"))
            #expect(!StyleSheet.supports("-webkit-text-stroke: \(width) green"))
        }
        #expect(StyleSheet.supports("-webkit-text-stroke: red"))
        #expect(!StyleSheet.supports("-webkit-text-stroke: red blue"))
        #expect(!StyleSheet.supports("-webkit-text-stroke: thin 2px"))

        let style = StyleSheet(
            """
            p { -webkit-text-stroke: 2px red; -webkit-text-stroke: -1px green;
                -webkit-text-stroke-width: 5% }
            """,
            viewportWidth: 320
        ).style(for: Node(tag: "p"))
        #expect(style["-webkit-text-stroke-width"] == "2px")
        #expect(style["-webkit-text-stroke-color"].flatMap(serializedCSSColor) == "rgb(255, 0, 0)")
    }

    @Test func textEmphasisValidatesExpandsAndInherits() {
        #expect(StyleSheet.propertyValue("none", for: "text-emphasis-style") == "none")
        #expect(StyleSheet.propertyValue("filled", for: "text-emphasis-style") == "filled circle")
        #expect(StyleSheet.propertyValue("open", for: "text-emphasis-style") == "open circle")
        #expect(StyleSheet.propertyValue("dot", for: "text-emphasis-style") == "filled dot")
        #expect(StyleSheet.propertyValue("sesame open", for: "text-emphasis-style") == "open sesame")
        #expect(StyleSheet.propertyValue("'*'", for: "text-emphasis-style") == "\"*\"")
        #expect(StyleSheet.propertyValue("over", for: "text-emphasis-position") == "over right")
        #expect(StyleSheet.propertyValue("left under", for: "text-emphasis-position") == "under left")
        #expect(StyleSheet.supports("text-emphasis: open triangle red"))
        #expect(StyleSheet.supports("text-emphasis-position: under left"))
        #expect(!StyleSheet.supports("text-emphasis-style: filled open"))
        #expect(!StyleSheet.supports("text-emphasis-style: dot circle"))
        #expect(!StyleSheet.supports("text-emphasis-style: none dot"))
        #expect(!StyleSheet.supports("text-emphasis-position: left"))
        #expect(!StyleSheet.supports("text-emphasis-position: over under"))
        #expect(!StyleSheet.supports("text-emphasis: '*' dot"))

        let sheet = StyleSheet(
            """
            p { text-emphasis-position: under left; text-emphasis: open dot red; }
            p.reset { text-emphasis: none; }
            """,
            viewportWidth: 320
        )
        let parent = Node(tag: "p")
        let child = Node(tag: "span")
        _ = parent.append(child)
        let parentStyle = sheet.style(for: parent)
        #expect(parentStyle["text-emphasis-style"] == "open dot")
        #expect(parentStyle["text-emphasis-color"].flatMap(serializedCSSColor) == "rgb(255, 0, 0)")
        #expect(parentStyle["text-emphasis-position"] == "under left")

        let childStyle = sheet.style(for: child, inheriting: parentStyle)
        #expect(childStyle["text-emphasis-style"] == "open dot")
        #expect(childStyle["text-emphasis-color"].flatMap(serializedCSSColor) == "rgb(255, 0, 0)")
        #expect(childStyle["text-emphasis-position"] == "under left")

        let reset = sheet.style(for: Node(tag: "p", attributes: ["class": "reset"]))
        #expect(reset["text-emphasis-style"] == "none")
        #expect(reset["text-emphasis-color"] == nil)
    }

    @Test func svgMarkerAndContextPaintValidation() {
        #expect(StyleSheet.supports("marker: none"))
        #expect(StyleSheet.supports("marker: url(#ArrowHead)"))
        #expect(StyleSheet.supports("marker-start: url(#StartCap)"))
        #expect(StyleSheet.supports("marker-mid: none"))
        #expect(StyleSheet.supports("marker-end: url(#EndCap)"))
        #expect(!StyleSheet.supports("marker: red"))
        #expect(!StyleSheet.supports("marker-start: url(#a) red"))
        #expect(!StyleSheet.supports("marker-end: url(#a) url(#b)"))

        #expect(StyleSheet.supports("fill: context-fill"))
        #expect(StyleSheet.supports("stroke: context-stroke"))
        #expect(StyleSheet.supports("fill: url(#grad) context-stroke"))
        #expect(!StyleSheet.supports("fill: url(#grad) url(#other)"))
        #expect(CSSParser.normalizedValue("CONTEXT-FILL", for: "fill") == "context-fill")
        #expect(CSSParser.normalizedValue("CONTEXT-STROKE", for: "stroke") == "context-stroke")

        let sheet = StyleSheet(
            """
            g { marker: url(#ArrowHead); marker-end: none; }
            path { fill: context-fill; stroke: context-stroke; }
            """,
            viewportWidth: 320
        )
        let group = Node(tag: "g", namespace: .svg)
        let child = Node(tag: "path", namespace: .svg)
        _ = group.append(child)
        let groupStyle = sheet.style(for: group)
        #expect(groupStyle["marker-start"] == ##"url("#ArrowHead")"##)
        #expect(groupStyle["marker-mid"] == ##"url("#ArrowHead")"##)
        #expect(groupStyle["marker-end"] == "none")

        let childStyle = sheet.style(for: child, inheriting: groupStyle)
        #expect(childStyle["marker-start"] == ##"url("#ArrowHead")"##)
        #expect(childStyle["marker-mid"] == ##"url("#ArrowHead")"##)
        #expect(childStyle["marker-end"] == "none")
        #expect(childStyle["fill"] == "context-fill")
        #expect(childStyle["stroke"] == "context-stroke")

        let presented = Node(
            tag: "path",
            namespace: .svg,
            attributes: ["marker-start": "url(#MixedCase)"]
        )
        #expect(sheet.style(for: presented)["marker-start"] == ##"url("#MixedCase")"##)
    }

    @Test("CSS Motion Path properties validate, normalize, and expand offset shorthand")
    func motionPathSyntaxAndShorthand() {
        for valid in [
            ("offset-path", "none"),
            ("offset-path", #"path("M 0 0 L 100 0")"#),
            ("offset-path", #"path(evenodd, "M 0 0 L 100 0 Z")"#),
            ("offset-path", "ray(90deg)"),
            ("offset-path", "ray(45deg closest-corner contain at 25% 75%)"),
            ("offset-distance", "50%"),
            ("offset-distance", "20px"),
            ("offset-rotate", "auto"),
            ("offset-rotate", "reverse"),
            ("offset-rotate", "45deg"),
            ("offset-rotate", "auto 30deg"),
            ("offset-rotate", "30deg auto"),
            ("offset-rotate", "reverse 15deg"),
            ("offset-anchor", "auto"),
            ("offset-anchor", "left top"),
            ("offset-position", "normal"),
            ("offset-position", "auto"),
            ("offset-position", "20% 80%"),
        ] {
            #expect(StyleSheet.propertyValue(valid.1, for: valid.0) != nil, "\(valid.0): \(valid.1)")
        }

        for invalid in [
            ("offset-path", #"path("")"#),
            ("offset-path", #"path("L 10 10")"#),
            ("offset-path", #"path("M 10")"#),
            ("offset-path", "path(10 10)"),
            ("offset-path", "ray()"),
            ("offset-path", "ray(45px)"),
            ("offset-path", "ray(45deg bogus)"),
            ("offset-path", "bogus()"),
            ("offset-distance", "45deg"),
            ("offset-distance", "50"),
            ("offset-rotate", "auto reverse"),
            ("offset-rotate", "45px"),
            ("offset-rotate", "auto 10deg 20deg"),
            ("offset-anchor", "bogus"),
            ("offset-position", "bogus"),
        ] {
            #expect(StyleSheet.propertyValue(invalid.1, for: invalid.0) == nil, "\(invalid.0): \(invalid.1)")
        }

        let sheet = StyleSheet(
            #"""
            .a { offset: path("M 0 0 L 100 0") 50% auto 90deg / 0% 0%; }
            .b { offset: 25% 75% ray(90deg) reverse 20px; }
            .c { offset: path("M 0 0 L 100 0"); }
            .d { offset: path("M 0 0 L 100 0") 50% / ; }
            """#,
            viewportWidth: 320
        )
        let a = sheet.style(for: Node(tag: "div", attributes: ["class": "a"]))
        #expect(a["offset-path"] == #"path("M 0 0 L 100 0")"#)
        #expect(a["offset-distance"] == "50%")
        #expect(a["offset-rotate"] == "auto 90deg")
        #expect(a["offset-anchor"] == "0% 0%")
        #expect(a["offset-position"] == "normal")

        let b = sheet.style(for: Node(tag: "div", attributes: ["class": "b"]))
        #expect(b["offset-position"] == "25% 75%")
        #expect(b["offset-path"] == "ray(90deg)")
        #expect(b["offset-distance"] == "20px")
        #expect(b["offset-rotate"] == "reverse")
        #expect(b["offset-anchor"] == "auto")

        let c = sheet.style(for: Node(tag: "div", attributes: ["class": "c"]))
        #expect(c["offset-distance"] == "0px")
        #expect(c["offset-rotate"] == "auto")

        let d = sheet.style(for: Node(tag: "div", attributes: ["class": "d"]))
        #expect(d["offset-path"] == nil)
    }

    @Test func textBoxPropertiesValidateNormalizeExpandAndInherit() {
        for (property, input, expected) in [
            ("text-box-trim", "none", "none"),
            ("text-box-trim", "TRIM-START", "trim-start"),
            ("text-box-trim", "trim-end", "trim-end"),
            ("text-box-trim", "trim-both", "trim-both"),
            ("text-box-edge", "auto", "auto"),
            ("text-box-edge", "text", "text"),
            ("text-box-edge", "text text", "text"),
            ("text-box-edge", "cap", "cap alphabetic"),
            ("text-box-edge", "ex", "ex alphabetic"),
            ("text-box-edge", "cap alphabetic", "cap alphabetic"),
            ("text-box-edge", "ex text", "ex text"),
            ("text-box-edge", "ideographic", "ideographic"),
            ("text-box-edge", "ideographic-ink", "ideographic-ink"),
            ("text-box-edge", "ideographic ideographic", "ideographic"),
        ] {
            #expect(StyleSheet.propertyValue(input, for: property) == expected, "\(property): \(input)")
        }

        for (property, invalid) in [
            ("text-box-trim", "both"),
            ("text-box-trim", "trim-start trim-end"),
            ("text-box-edge", "alphabetic"),
            ("text-box-edge", "alphabetic cap"),
            ("text-box-edge", "cap cap"),
            ("text-box-edge", "auto text"),
            ("text-box-edge", "cap alphabetic text"),
            ("text-box", "normal cap"),
            ("text-box", "cap trim-both alphabetic"),
            ("text-box", "trim-start trim-end"),
        ] {
            #expect(StyleSheet.propertyValue(invalid, for: property) == nil, "\(property): \(invalid)")
        }

        let sheet = StyleSheet(
            """
            .n { text-box: normal; }
            .c { text-box: cap; }
            .t { text-box: trim-start; }
            .b { text-box: cap alphabetic trim-end; }
            .parent { text-box: trim-both ex alphabetic; }
            """,
            viewportWidth: 320
        )
        let n = sheet.style(for: Node(tag: "div", attributes: ["class": "n"]))
        #expect(n["text-box-trim"] == "none")
        #expect(n["text-box-edge"] == "auto")

        let c = sheet.style(for: Node(tag: "div", attributes: ["class": "c"]))
        #expect(c["text-box-trim"] == "trim-both")
        #expect(c["text-box-edge"] == "cap alphabetic")

        let t = sheet.style(for: Node(tag: "div", attributes: ["class": "t"]))
        #expect(t["text-box-trim"] == "trim-start")
        #expect(t["text-box-edge"] == "auto")

        let b = sheet.style(for: Node(tag: "div", attributes: ["class": "b"]))
        #expect(b["text-box-trim"] == "trim-end")
        #expect(b["text-box-edge"] == "cap alphabetic")

        // text-box-edge inherits; text-box-trim does not.
        let parent = sheet.style(for: Node(tag: "div", attributes: ["class": "parent"]))
        let child = sheet.style(for: Node(tag: "div"), inheriting: parent)
        #expect(child["text-box-trim"] == nil)
        #expect(child["text-box-edge"] == "ex alphabetic")
    }

    @Test("border-image shorthand expands, resets omitted longhands, validates, and serializes")
    func borderImageShorthandAndValidation() {
        let sheet = StyleSheet(
            """
            .full { border-image: url("frame.png") 30 fill / 10px 20px / 5px round space; }
            .reordered { border-image: round 20% linear-gradient(red, blue); }
            .no-spaces { border-image: url(a.png) 15/2/4px repeat; }
            .omitted-width { border-image: url(a.png) 25 / / 6px; }
            .fill-first { border-image: fill 10 20 / auto; }
            .reset {
                border-image-source: url("old.png");
                border-image-slice: 40 fill;
                border-image-width: 8px;
                border-image-outset: 4px;
                border-image-repeat: round;
                border-image: url("new.png");
            }
            .slash-in-url { border-image: url("dir/frame.png") 12 / 3px; }
            .reject {
                border-image: url("keep.png") 10 / 2px / 1px round;
                border-image: /;
                border-image: / 10px;
                border-image: 10 /;
                border-image: 10 / round;
                border-image: 10 / /;
                border-image: 10 / 2px /;
                border-image: 10 / 2px / 3px / 4px;
                border-image: -10;
                border-image: 10 / -2;
                border-image: 10 / 2 / -3px;
                border-image: 10 / 2 / 50%;
                border-image: 10 fill 20;
                border-image: fill;
                border-image: 1 2 3 4 5;
                border-image: round round stretch;
                border-image: url(a.png) url(b.png);
                border-image: 10 url(a.png) 20;
                border-image: 10px;
            }
            """,
            viewportWidth: 320
        )

        let full = sheet.style(for: Node(tag: "div", attributes: ["class": "full"]))
        #expect(full["border-image-source"] == #"url("frame.png")"#)
        #expect(full["border-image-slice"] == "30 fill")
        #expect(full["border-image-width"] == "10px 20px")
        #expect(full["border-image-outset"] == "5px")
        #expect(full["border-image-repeat"] == "round space")

        let reordered = sheet.style(for: Node(tag: "div", attributes: ["class": "reordered"]))
        #expect(reordered["border-image-source"] == "linear-gradient(red, blue)")
        #expect(reordered["border-image-slice"] == "20%")
        #expect(reordered["border-image-width"] == "1")
        #expect(reordered["border-image-outset"] == "0")
        #expect(reordered["border-image-repeat"] == "round")

        let noSpaces = sheet.style(for: Node(tag: "div", attributes: ["class": "no-spaces"]))
        #expect(noSpaces["border-image-source"] == #"url("a.png")"#)
        #expect(noSpaces["border-image-slice"] == "15")
        #expect(noSpaces["border-image-width"] == "2")
        #expect(noSpaces["border-image-outset"] == "4px")
        #expect(noSpaces["border-image-repeat"] == "repeat")

        let omittedWidth = sheet.style(for: Node(tag: "div", attributes: ["class": "omitted-width"]))
        #expect(omittedWidth["border-image-slice"] == "25")
        #expect(omittedWidth["border-image-width"] == "1")
        #expect(omittedWidth["border-image-outset"] == "6px")

        let fillFirst = sheet.style(for: Node(tag: "div", attributes: ["class": "fill-first"]))
        #expect(fillFirst["border-image-source"] == "none")
        #expect(fillFirst["border-image-slice"] == "fill 10 20")
        #expect(fillFirst["border-image-width"] == "auto")

        // Omitted longhands reset to initial values.
        let reset = sheet.style(for: Node(tag: "div", attributes: ["class": "reset"]))
        #expect(reset["border-image-source"] == #"url("new.png")"#)
        #expect(reset["border-image-slice"] == "100%")
        #expect(reset["border-image-width"] == "1")
        #expect(reset["border-image-outset"] == "0")
        #expect(reset["border-image-repeat"] == "stretch")

        let slashInURL = sheet.style(for: Node(tag: "div", attributes: ["class": "slash-in-url"]))
        #expect(slashInURL["border-image-source"] == #"url("dir/frame.png")"#)
        #expect(slashInURL["border-image-slice"] == "12")
        #expect(slashInURL["border-image-width"] == "3px")

        // Invalid declarations leave the earlier valid shorthand intact.
        let reject = sheet.style(for: Node(tag: "div", attributes: ["class": "reject"]))
        #expect(reject["border-image-source"] == #"url("keep.png")"#)
        #expect(reject["border-image-slice"] == "10")
        #expect(reject["border-image-width"] == "2px")
        #expect(reject["border-image-outset"] == "1px")
        #expect(reject["border-image-repeat"] == "round")

        // CSS.supports() for shorthand and longhands.
        #expect(StyleSheet.supports("border-image: url(a.png) 30 / 10px / 5px round"))
        #expect(StyleSheet.supports("border-image: 30 / / 5px"))
        #expect(StyleSheet.supports("border-image-slice: 10% 20% fill"))
        #expect(StyleSheet.supports("border-image-width: auto 2 10% 5px"))
        #expect(StyleSheet.supports("border-image-outset: 0 2 5px"))
        #expect(StyleSheet.supports("border-image-repeat: space round"))
        #expect(!StyleSheet.supports("border-image: 10 / /"))
        #expect(!StyleSheet.supports("border-image: 10 fill 20"))
        #expect(!StyleSheet.supports("border-image-slice: -10"))
        #expect(!StyleSheet.supports("border-image-slice: 10px"))
        #expect(!StyleSheet.supports("border-image-outset: 50%"))
        #expect(!StyleSheet.supports("border-image-repeat: invalid"))

        // CSSOM shorthand serialization.
        let fullDecl = StyleSheet.inlineStyle(#"border-image: url("a.png") 30 fill / 10px / 5px round"#)
        #expect(
            fullDecl.value(for: "border-image")
                == #"url("a.png") 30 fill / 10px / 5px round"#
        )
        let omittedDecl = StyleSheet.inlineStyle(#"border-image: url("a.png") 25 / / 6px"#)
        #expect(omittedDecl.value(for: "border-image") == #"url("a.png") 25 / / 6px"#)
        let resetDecl = StyleSheet.inlineStyle("border-image: none")
        #expect(resetDecl.value(for: "border-image") == "none")
        let mixedDecl = StyleSheet.inlineStyle(
            #"border-image: url("a.png") 10; border-image-repeat: round !important;"#
        )
        #expect(mixedDecl.value(for: "border-image") == "")
    }

    @Test(
        "vendor-prefixed compatibility properties parse, inherit, compute, and keep unknown names unsupported"
    )
    func vendorPrefixedCompatibilityProperties() {
        // Supported WebKit/Blink compatibility properties.
        #expect(StyleSheet.supports("-webkit-box-decoration-break: clone"))
        #expect(StyleSheet.supports("-webkit-tap-highlight-color: red"))
        #expect(StyleSheet.supports("-webkit-tap-highlight-color: transparent"))
        #expect(StyleSheet.supports("-webkit-tap-highlight-color: currentcolor"))
        #expect(StyleSheet.supports("-webkit-tap-highlight-color: rgba(10, 20, 30, 0.5)"))
        #expect(StyleSheet.supports("-webkit-font-smoothing: auto"))
        #expect(StyleSheet.supports("-webkit-font-smoothing: none"))
        #expect(StyleSheet.supports("-webkit-font-smoothing: antialiased"))
        #expect(StyleSheet.supports("-webkit-font-smoothing: subpixel-antialiased"))
        #expect(CSSParser.normalizedValue("ANTIALIASED", for: "-webkit-font-smoothing") == "antialiased")
        #expect(CSSParser.normalizedValue("RED", for: "-webkit-tap-highlight-color") == "red")

        // Invalid values are rejected.
        for invalid in ["", "bogus", "12px", "none", "red blue"] {
            #expect(!StyleSheet.supports("-webkit-tap-highlight-color: \(invalid)"))
        }
        for invalid in ["", "bogus", "grayscale", "auto none"] {
            #expect(!StyleSheet.supports("-webkit-font-smoothing: \(invalid)"))
        }

        // Unsupported legacy/Gecko-only prefixed names remain rejected.
        for unsupported in [
            "-webkit-text-decoration: underline",
            "-webkit-hyphens: auto",
            "-moz-osx-font-smoothing: grayscale",
            "-webkit-unknown-property: value",
        ] {
            #expect(!StyleSheet.supports(unsupported))
        }

        // Diagnostics only report the unsupported names.
        let source = """
            .host {
                -webkit-box-decoration-break: clone;
                -webkit-tap-highlight-color: red;
                -webkit-font-smoothing: antialiased;
                -webkit-text-decoration: underline;
                -webkit-hyphens: auto;
                -moz-osx-font-smoothing: grayscale;
                -webkit-unknown-property: 1;
            }
            """
        var diagnostics: [String] = []
        _ = StyleSheet.parseAuthorSheet(
            source,
            viewportWidth: 800,
            unsupported: { name, _, _ in diagnostics.append(name) }
        )
        let sheet = StyleSheet(source, viewportWidth: 800)
        #expect(
            diagnostics == [
                "-webkit-text-decoration",
                "-webkit-hyphens",
                "-moz-osx-font-smoothing",
                "-webkit-unknown-property",
            ]
        )

        // Computed values, initial values, inheritance, and fallback recovery.
        let host = Node(tag: "div", attributes: ["class": "host"])
        let plain = Node(tag: "div")
        let hostStyle = sheet.style(for: host)
        #expect(hostStyle["-webkit-tap-highlight-color"] == "red")
        #expect(hostStyle["-webkit-font-smoothing"] == "antialiased")
        #expect(hostStyle["-webkit-text-decoration"] == nil)
        #expect(hostStyle["-webkit-hyphens"] == nil)
        #expect(hostStyle["-moz-osx-font-smoothing"] == nil)

        let childStyle = sheet.style(for: plain, inheriting: hostStyle)
        #expect(childStyle["-webkit-tap-highlight-color"] == "red")
        #expect(childStyle["-webkit-font-smoothing"] == "antialiased")

        func resolved(_ style: ComputedStyle) -> CSSResolvedStyle {
            CSSResolvedStyle(
                style: style,
                viewport: CGSize(width: 800, height: 600),
                rootFontSize: { 16 },
                box: nil
            )
        }
        let initial = resolved(sheet.style(for: plain))
        #expect(initial.value(for: "-webkit-tap-highlight-color") == "rgba(0, 0, 0, 0.18)")
        #expect(initial.value(for: "-webkit-font-smoothing") == "auto")
        let computed = resolved(hostStyle)
        #expect(computed.value(for: "-webkit-tap-highlight-color") == "rgb(255, 0, 0)")
        #expect(computed.value(for: "-webkit-font-smoothing") == "antialiased")

        // Inline style keeps each property's own name and ignores invalid overrides.
        let inline = StyleSheet.inlineStyle(
            "-webkit-tap-highlight-color: blue; -webkit-tap-highlight-color: bogus; "
                + "-webkit-font-smoothing: ANTIALIASED; -webkit-font-smoothing: grayscale; "
                + "-webkit-text-decoration: underline; -webkit-hyphens: auto; "
                + "-moz-osx-font-smoothing: grayscale"
        )
        #expect(inline.value(for: "-webkit-tap-highlight-color") == "blue")
        #expect(inline.value(for: "-webkit-font-smoothing") == "antialiased")
        #expect(inline.value(for: "-webkit-text-decoration") == "")
        #expect(inline.value(for: "-webkit-hyphens") == "")
        #expect(inline.value(for: "-moz-osx-font-smoothing") == "")
        #expect(
            inline.cssText
                == "-webkit-tap-highlight-color: blue; -webkit-font-smoothing: antialiased;"
        )

        // currentcolor resolves against element color.
        let currentSheet = StyleSheet(
            ".ink { color: #008000; -webkit-tap-highlight-color: currentcolor; }",
            viewportWidth: 800
        )
        let inkComputed = resolved(currentSheet.style(for: Node(tag: "div", attributes: ["class": "ink"])))
        #expect(inkComputed.value(for: "-webkit-tap-highlight-color") == "rgb(0, 128, 0)")
    }

    @Test("core keyword and positive integer properties validate values and preserve earlier declarations")
    func coreKeywordAndIntegerValidation() {
        let keywordCases: [(property: String, valid: [String], invalid: [String])] = [
            (
                "resize", ["none", "both", "horizontal", "vertical", "block", "inline"],
                ["auto", "both horizontal"]
            ),
            ("table-layout", ["auto", "fixed"], ["collapse", "auto fixed"]),
            ("empty-cells", ["show", "hide"], ["visible", "none"]),
            ("caption-side", ["top", "bottom"], ["left", "right", "inline-start"]),
            ("visibility", ["visible", "hidden", "collapse"], ["none", "auto"]),
            (
                "clear", ["none", "left", "right", "both", "inline-start", "inline-end"],
                ["top", "left right"]
            ),
            ("direction", ["ltr", "rtl"], ["auto", "left"]),
            (
                "unicode-bidi",
                ["normal", "embed", "isolate", "bidi-override", "isolate-override", "plaintext"],
                ["override", "isolate embed"]
            ),
            (
                "white-space-collapse",
                ["collapse", "discard", "preserve", "preserve-breaks", "preserve-spaces", "break-spaces"],
                ["nowrap", "normal"]
            ),
            ("text-wrap-mode", ["wrap", "nowrap"], ["balance", "pre"]),
            (
                "text-wrap-style", ["auto", "balance", "stable", "pretty", "avoid-short-last-line"],
                ["nowrap", "wrap"]
            ),
            (
                "pointer-events",
                [
                    "auto", "none", "visiblePainted", "visibleFill", "visibleStroke", "visible",
                    "painted", "fill", "stroke", "all", "bounding-box",
                ],
                ["hover", "visible painted"]
            ),
            ("box-sizing", ["content-box", "border-box"], ["padding-box", "auto"]),
            (
                "appearance",
                [
                    "none", "auto", "base", "base-select", "textfield", "menulist-button", "button",
                    "checkbox", "listbox", "menulist", "meter", "progress-bar", "push-button", "radio",
                    "searchfield", "slider-horizontal", "square-button", "textarea",
                ],
                ["bogus", "none auto"]
            ),
            ("border-collapse", ["collapse", "separate"], ["none", "hidden"]),
            ("scroll-behavior", ["auto", "smooth"], ["instant", "none"]),
            ("scrollbar-width", ["auto", "thin", "none"], ["thick", "2px"]),
            ("clip-rule", ["nonzero", "evenodd"], ["none", "winding"]),
        ]
        for entry in keywordCases {
            for value in entry.valid {
                #expect(StyleSheet.supports("\(entry.property): \(value)"), "\(entry.property): \(value)")
                #expect(
                    CSSParser.normalizedValue(value.uppercased(), for: entry.property) == value.lowercased(),
                    "\(entry.property): \(value)"
                )
            }
            for value in entry.invalid {
                #expect(!StyleSheet.supports("\(entry.property): \(value)"), "\(entry.property): \(value)")
                let style = StyleSheet(
                    "div { \(entry.property): \(entry.valid[0]); \(entry.property): \(value); }",
                    viewportWidth: 800
                ).style(for: Node(tag: "div"))
                #expect(
                    style[entry.property] == entry.valid[0].lowercased(),
                    "\(entry.property) should keep \(entry.valid[0]) after rejecting \(value)"
                )
            }
        }

        // Multi-token touch-action validation.
        for valid in [
            "auto", "none", "manipulation", "pan-x", "pan-left", "pan-right", "pan-y", "pan-up",
            "pan-down", "pinch-zoom", "pan-x pan-y", "pan-left pan-up pinch-zoom", "pinch-zoom pan-x",
        ] {
            #expect(StyleSheet.supports("touch-action: \(valid)"), "touch-action: \(valid)")
        }
        #expect(
            CSSParser.normalizedValue("PAN-LEFT  Pinch-Zoom", for: "touch-action") == "pan-left pinch-zoom"
        )
        for invalid in [
            "", "pan", "auto none", "manipulation pinch-zoom", "pan-x pan-left", "pan-y pan-down",
            "pinch-zoom pinch-zoom", "none pan-x", "pan-x invalid",
        ] {
            #expect(!StyleSheet.supports("touch-action: \(invalid)"), "touch-action: \(invalid)")
        }
        let touchStyle = StyleSheet(
            "div { touch-action: pan-x pinch-zoom; touch-action: pan-x pan-right; }",
            viewportWidth: 800
        ).style(for: Node(tag: "div"))
        #expect(touchStyle["touch-action"] == "pan-x pinch-zoom")

        // Multi-token scrollbar-gutter validation and canonical ordering.
        for (input, expected) in [
            ("auto", "auto"),
            ("stable", "stable"),
            ("stable both-edges", "stable both-edges"),
            ("BOTH-EDGES  Stable", "stable both-edges"),
        ] {
            #expect(StyleSheet.supports("scrollbar-gutter: \(input)"), "scrollbar-gutter: \(input)")
            #expect(CSSParser.normalizedValue(input, for: "scrollbar-gutter") == expected)
        }
        for invalid in [
            "", "both-edges", "auto stable", "auto both-edges", "stable stable", "stable both-edges extra",
        ] {
            #expect(!StyleSheet.supports("scrollbar-gutter: \(invalid)"), "scrollbar-gutter: \(invalid)")
        }
        let gutterStyle = StyleSheet(
            "div { scrollbar-gutter: stable both-edges; scrollbar-gutter: both-edges; }",
            viewportWidth: 800
        ).style(for: Node(tag: "div"))
        #expect(gutterStyle["scrollbar-gutter"] == "stable both-edges")

        // scrollbar-color validation, serialization, and inheritance.
        for (input, expected) in [
            ("auto", "auto"),
            ("AUTO", "auto"),
            ("rebeccapurple green", "rebeccapurple green"),
            ("#f00 #00ff00", "rgb(255, 0, 0) rgb(0, 255, 0)"),
            ("rgb(1, 2, 3) rgba(4, 5, 6, 0.5)", "rgb(1, 2, 3) rgba(4, 5, 6, 0.5)"),
            ("currentColor red", "currentcolor red"),
            (
                "light-dark(#111, #eee) light-dark(white, black)",
                "light-dark(rgb(17, 17, 17), rgb(238, 238, 238)) light-dark(white, black)"
            ),
            ("CanvasText Canvas", "canvastext canvas"),
        ] {
            #expect(StyleSheet.supports("scrollbar-color: \(input)"), "scrollbar-color: \(input)")
            #expect(CSSParser.normalizedValue(input, for: "scrollbar-color") == expected)
        }
        for invalid in [
            "", "red", "currentcolor", "red green blue", "auto auto", "auto red", "red auto",
            "red bogus", "rgb(1, 2) red", ") red blue", "rgb(1, 2, 3)rgb(4, 5, 6)",
        ] {
            #expect(!StyleSheet.supports("scrollbar-color: \(invalid)"), "scrollbar-color: \(invalid)")
        }
        let scrollbarSheet = StyleSheet(
            """
            div { scrollbar-color: #112233 #445566; scrollbar-color: red; }
            .reset { scrollbar-color: auto; }
            """,
            viewportWidth: 800
        )
        let scrollbarParent = scrollbarSheet.style(for: Node(tag: "div"))
        #expect(scrollbarParent["scrollbar-color"] == "#112233 #445566")
        let scrollbarChild = scrollbarSheet.style(for: Node(tag: "span"), inheriting: scrollbarParent)
        #expect(scrollbarChild["scrollbar-color"] == "#112233 #445566")
        let scrollbarReset = scrollbarSheet.style(
            for: Node(tag: "span", attributes: ["class": "reset"]),
            inheriting: scrollbarParent
        )
        #expect(scrollbarReset["scrollbar-color"] == "auto")

        // text-rendering validation, canonical camelCase serialization, and inheritance.
        for (input, expected) in [
            ("auto", "auto"),
            ("AUTO", "auto"),
            ("optimizeSpeed", "optimizeSpeed"),
            ("OPTIMIZESPEED", "optimizeSpeed"),
            ("optimizeLegibility", "optimizeLegibility"),
            ("optimizelegibility", "optimizeLegibility"),
            ("geometricPrecision", "geometricPrecision"),
            ("GEOMETRICPRECISION", "geometricPrecision"),
        ] {
            #expect(StyleSheet.supports("text-rendering: \(input)"), "text-rendering: \(input)")
            #expect(CSSParser.normalizedValue(input, for: "text-rendering") == expected)
        }
        for invalid in ["", "fast", "crispEdges", "auto optimizeSpeed", "12px"] {
            #expect(!StyleSheet.supports("text-rendering: \(invalid)"), "text-rendering: \(invalid)")
        }
        let textRenderingSheet = StyleSheet(
            """
            div { text-rendering: optimizeSpeed; text-rendering: bogus; }
            .reset { text-rendering: auto; }
            """,
            viewportWidth: 800
        )
        let trParent = textRenderingSheet.style(for: Node(tag: "div"))
        #expect(trParent["text-rendering"] == "optimizeSpeed")
        let trChild = textRenderingSheet.style(for: Node(tag: "span"), inheriting: trParent)
        #expect(trChild["text-rendering"] == "optimizeSpeed")
        let trReset = textRenderingSheet.style(
            for: Node(tag: "span", attributes: ["class": "reset"]),
            inheriting: trParent
        )
        #expect(trReset["text-rendering"] == "auto")

        // Positive integer properties: orphans and widows.
        for property in ["orphans", "widows"] {
            for (input, expected) in [("1", "1"), ("2", "2"), ("+3", "3"), ("calc(2)", "calc(2)")] {
                #expect(StyleSheet.supports("\(property): \(input)"), "\(property): \(input)")
                #expect(CSSParser.normalizedValue(input, for: property) == expected)
            }
            // CSS Values 4 §10.9.3: math functions clamp to [1, ∞] rather than failing at parse time.
            for clamped in ["calc(0)", "calc(-2)"] {
                #expect(StyleSheet.supports("\(property): \(clamped)"), "\(property): \(clamped)")
                let style = StyleSheet(
                    "div { \(property): 3; \(property): \(clamped); }",
                    viewportWidth: 800
                ).style(for: Node(tag: "div"))
                #expect(style[property] == "1", "\(property) should clamp \(clamped) to 1")
            }
            for invalid in ["0", "+0", "-0", "-1", "1.5", "2.0", "1e2", "2px", "auto", "none"] {
                #expect(!StyleSheet.supports("\(property): \(invalid)"), "\(property): \(invalid)")
                let style = StyleSheet(
                    "div { \(property): 3; \(property): \(invalid); }",
                    viewportWidth: 800
                ).style(for: Node(tag: "div"))
                #expect(style[property] == "3", "\(property) should keep 3 after rejecting \(invalid)")
            }
        }
    }

    @Test("CSS Anchor Positioning properties and anchor() syntax validate accurately")
    func anchorPositioningValidation() {
        for (input, expected) in [
            ("none", "none"),
            ("NONE", "none"),
            ("--tip", "--tip"),
            ("--a, --b", "--a, --b"),
            ("--First,  --second", "--First, --second"),
        ] {
            #expect(StyleSheet.supports("anchor-name: \(input)"), "anchor-name: \(input)")
            #expect(CSSParser.normalizedValue(input, for: "anchor-name") == expected)
        }
        for invalid in ["", "tip", "-tip", "--a --b", "none, --a", "--a, none", "--a,"] {
            #expect(!StyleSheet.supports("anchor-name: \(invalid)"), "anchor-name: \(invalid)")
        }

        for (input, expected) in [
            ("none", "none"),
            ("NONE", "none"),
            ("all", "all"),
            ("ALL", "all"),
            ("--tip", "--tip"),
            ("--a, --b", "--a, --b"),
            ("--First,  --second", "--First, --second"),
        ] {
            #expect(StyleSheet.supports("anchor-scope: \(input)"), "anchor-scope: \(input)")
            #expect(CSSParser.normalizedValue(input, for: "anchor-scope") == expected)
        }
        for invalid in [
            "", "tip", "-tip", "--a --b", "none, --a", "all, --a", "--a, none", "--a, all",
            "none all", "all none", "--a,", ", --a",
        ] {
            #expect(!StyleSheet.supports("anchor-scope: \(invalid)"), "anchor-scope: \(invalid)")
        }
        let defaultResolved = CSSResolvedStyle(
            style: ComputedStyle(),
            viewport: CGSize(width: 800, height: 600),
            rootFontSize: { 16 },
            box: nil
        )
        #expect(defaultResolved.value(for: "anchor-scope") == "none")

        for (input, expected) in [
            ("auto", "auto"),
            ("normal", "normal"),
            ("AUTO", "auto"),
            ("--tip", "--tip"),
        ] {
            #expect(StyleSheet.supports("position-anchor: \(input)"), "position-anchor: \(input)")
            #expect(CSSParser.normalizedValue(input, for: "position-anchor") == expected)
        }
        for invalid in ["", "tip", "-tip", "--a, --b", "--a --b", "none"] {
            #expect(!StyleSheet.supports("position-anchor: \(invalid)"), "position-anchor: \(invalid)")
        }

        for (input, expected) in [
            ("anchor(bottom)", "anchor(bottom)"),
            ("anchor(--tip top)", "anchor(--tip top)"),
            ("anchor(right --tip)", "anchor(--tip right)"),
            ("anchor(center)", "anchor(center)"),
            ("anchor(50%)", "anchor(50%)"),
            ("anchor(inside)", "anchor(inside)"),
            ("anchor(outside)", "anchor(outside)"),
            ("anchor(start)", "anchor(start)"),
            ("anchor(end)", "anchor(end)"),
            ("anchor(self-start)", "anchor(self-start)"),
            ("anchor(self-end)", "anchor(self-end)"),
            ("anchor(--missing bottom, 24px)", "anchor(--missing bottom, 24px)"),
            ("anchor(bottom, calc(10px + 5px))", "anchor(bottom, calc(15px))"),
            ("anchor(bottom, 0)", "anchor(bottom, 0px)"),
        ] {
            #expect(StyleSheet.supports("top: \(input)"), "top: \(input)")
            #expect(CSSParser.normalizedValue(input, for: "top") == expected)
        }
        for invalid in [
            "anchor()",
            "anchor(--tip)",
            "anchor(foo)",
            "anchor(bottom top)",
            "anchor(--a --b bottom)",
            "anchor(bottom,)",
            "anchor(bottom, auto)",
            "anchor(bottom, inherit)",
            "anchor(bottom, 10px, 20px)",
            "anchor(bottom, anchor(top))",
            "anchor(bottom, red)",
        ] {
            #expect(!StyleSheet.supports("top: \(invalid)"), "top: \(invalid)")
        }
    }

    @Test("CSS Anchor Positioning anchor-size() and position-area validate accurately")
    func anchorSizeAndPositionAreaValidation() {
        for (input, expected) in [
            ("anchor-size()", "anchor-size()"),
            ("anchor-size(width)", "anchor-size(width)"),
            ("anchor-size(height)", "anchor-size(height)"),
            ("anchor-size(block)", "anchor-size(block)"),
            ("anchor-size(inline)", "anchor-size(inline)"),
            ("anchor-size(self-block)", "anchor-size(self-block)"),
            ("anchor-size(self-inline)", "anchor-size(self-inline)"),
            ("anchor-size(--tip)", "anchor-size(--tip)"),
            ("anchor-size(--tip height)", "anchor-size(--tip height)"),
            ("anchor-size(width --tip)", "anchor-size(--tip width)"),
            ("anchor-size(--missing height, 40px)", "anchor-size(--missing height, 40px)"),
            ("anchor-size(width, 50%)", "anchor-size(width, 50%)"),
            ("anchor-size(width, calc(10px + 5px))", "anchor-size(width, calc(15px))"),
            ("anchor-size(width, 0)", "anchor-size(width, 0px)"),
        ] {
            #expect(StyleSheet.supports("width: \(input)"), "width: \(input)")
            #expect(CSSParser.normalizedValue(input, for: "width") == expected)
        }
        for property in ["height", "min-width", "max-width", "min-height", "max-height"] {
            #expect(StyleSheet.supports("\(property): anchor-size(--tip width, 20px)"), "\(property)")
        }
        for invalid in [
            "anchor-size(foo)",
            "anchor-size(left)",
            "anchor-size(50%)",
            "anchor-size(--a --b)",
            "anchor-size(width height)",
            "anchor-size(, 20px)",
            "anchor-size(width,)",
            "anchor-size(width, auto)",
            "anchor-size(width, none)",
            "anchor-size(width, -10px)",
            "anchor-size(width, inherit)",
            "anchor-size(width, red)",
            "anchor-size(width, anchor-size(height))",
            "anchor-size(width, anchor(top))",
            "anchor-size(width, 10px, 20px)",
        ] {
            #expect(!StyleSheet.supports("width: \(invalid)"), "width: \(invalid)")
        }

        for (input, expected) in [
            ("none", "none"),
            ("NONE", "none"),
            ("top", "top"),
            ("top span-all", "top"),
            ("span-all left", "left"),
            ("center", "center"),
            ("center center", "center"),
            ("span-all", "span-all"),
            ("span-all span-all", "span-all"),
            ("bottom span-right", "bottom span-right"),
            ("left center", "left center"),
            ("y-start x-end", "y-start x-end"),
            ("span-y-end span-x-start", "span-y-end span-x-start"),
            ("block-end inline-start", "block-end inline-start"),
            ("span-block-start inline-end", "span-block-start inline-end"),
            ("start", "start"),
            ("start end", "start end"),
            ("self-start self-end", "self-start self-end"),
            ("self-end", "self-end"),
            ("self-block-start self-inline-end", "self-block-start self-inline-end"),
        ] {
            #expect(StyleSheet.supports("position-area: \(input)"), "position-area: \(input)")
            #expect(CSSParser.normalizedValue(input, for: "position-area") == expected)
        }
        for invalid in [
            "",
            "foo",
            "none top",
            "left right",
            "top bottom",
            "left span-right",
            "y-start y-end",
            "x-start x-end",
            "block-start block-end",
            "inline-start inline-end",
            "top inline-start",
            "left block-end",
            "top start",
            "x-start inline-end",
            "block-start start",
            "block-start self-inline-end",
            "start self-end",
            "top left center",
        ] {
            #expect(!StyleSheet.supports("position-area: \(invalid)"), "position-area: \(invalid)")
        }
    }

    @Test("margin-trim validates the axis form and the side form separately")
    func marginTrimValidation() {
        for (input, expected) in [
            ("none", "none"),
            ("NONE", "none"),
            ("block", "block"),
            ("inline", "inline"),
            ("inline block", "block inline"),
            ("block-start", "block-start"),
            ("block-end block-start", "block"),
            ("block-start block-end", "block"),
            ("inline-end block-end inline-start", "inline-start block-end inline-end"),
            ("inline-start block-start block-end inline-end", "block inline"),
        ] {
            #expect(StyleSheet.supports("margin-trim: \(input)"), "margin-trim: \(input)")
            #expect(CSSParser.normalizedValue(input, for: "margin-trim") == expected, "\(input)")
        }
        for invalid in [
            "", "auto", "start", "none block", "block block", "block-start block-start",
            "block block-start", "inline-start inline", "block inline inline",
            "block-start, inline-start", "block-start 1px",
        ] {
            #expect(!StyleSheet.supports("margin-trim: \(invalid)"), "margin-trim: \(invalid)")
        }
    }

    @Test("position-try-fallbacks validates <position-area> and tactics, and position-try expands")
    func positionTryValidationAndShorthand() {
        for (input, expected) in [
            ("none", "none"),
            ("NONE", "none"),
            ("flip-block", "flip-block"),
            ("FLIP-BLOCK FLIP-INLINE", "flip-block flip-inline"),
            ("--above", "--above"),
            ("--MyRule flip-block", "--MyRule flip-block"),
            ("flip-block --MyRule", "--MyRule flip-block"),
            ("flip-block flip-inline --above", "--above flip-block flip-inline"),
            ("top", "top"),
            ("TOP SPAN-LEFT", "top span-left"),
            ("center center", "center"),
            ("top span-all", "top"),
            ("block-start inline-end", "block-start inline-end"),
            (
                "--above, top span-left, flip-block, bottom right",
                "--above, top span-left, flip-block, bottom right"
            ),
        ] {
            #expect(
                StyleSheet.supports("position-try-fallbacks: \(input)"),
                "position-try-fallbacks: \(input)"
            )
            #expect(
                CSSParser.normalizedValue(input, for: "position-try-fallbacks") == expected,
                "\(input)"
            )
        }
        for invalid in [
            "",
            "none, top",
            "top, none",
            "flip-block,",
            ", flip-block",
            "flip-block, , top",
            "flip-block flip-block",
            "--a --b",
            "flip-block --a flip-inline",
            "top flip-block",
            "flip-block top",
            "--a top",
            "top bottom",
            "normal",
            "most-width",
            "bogus",
        ] {
            #expect(
                !StyleSheet.supports("position-try-fallbacks: \(invalid)"),
                "position-try-fallbacks: \(invalid)"
            )
        }

        // Shorthand expansion: `<'position-try-order'>? <'position-try-fallbacks'>`.
        func expanded(_ value: String) -> [String: String] {
            Dictionary(
                uniqueKeysWithValues: CSSParser.declarations("position-try: \(value)").map {
                    ($0.name, $0.value)
                }
            )
        }
        #expect(
            expanded("none") == [
                "position-try-order": "normal", "position-try-fallbacks": "none",
            ]
        )
        #expect(
            expanded("top, flip-block") == [
                "position-try-order": "normal", "position-try-fallbacks": "top, flip-block",
            ]
        )
        #expect(
            expanded("most-width top left, --above flip-block") == [
                "position-try-order": "most-width",
                "position-try-fallbacks": "top left, --above flip-block",
            ]
        )
        #expect(
            expanded("normal bottom") == [
                "position-try-order": "normal", "position-try-fallbacks": "bottom",
            ]
        )
        #expect(
            expanded("MOST-HEIGHT NONE") == [
                "position-try-order": "most-height", "position-try-fallbacks": "none",
            ]
        )
        #expect(
            expanded("inherit") == [
                "position-try-order": "inherit", "position-try-fallbacks": "inherit",
            ]
        )

        for valid in [
            "none",
            "top",
            "top left, flip-block",
            "most-width top, bottom",
            "most-inline-size --a flip-inline, left",
            "normal flip-start",
        ] {
            #expect(StyleSheet.supports("position-try: \(valid)"), "position-try: \(valid)")
        }
        for invalid in [
            "",
            "most-width",
            "normal",
            "flip-block most-width",
            "most-width, flip-block",
            "most-width most-height flip-block",
            "most-width bogus",
            "most-width none, top",
        ] {
            #expect(!StyleSheet.supports("position-try: \(invalid)"), "position-try: \(invalid)")
            #expect(CSSParser.declarations("position-try: \(invalid)").isEmpty, "position-try: \(invalid)")
        }
    }

    @Test("anchor() and anchor-size() validate inside CSS math functions and on inset/margin properties")
    func anchorFunctionsInMathAndInsetMargin() {
        for (property, input, expected) in [
            ("top", "calc(anchor(bottom) + 8px)", "calc(anchor(bottom) + 8px)"),
            ("left", "calc(anchor(right --tip) + 4px)", "calc(anchor(--tip right) + 4px)"),
            ("top", "min(anchor(bottom), 120px)", "min(anchor(bottom), 120px)"),
            ("right", "max(anchor(left) - 10px, 0px)", "max(anchor(left) - 10px, 0px)"),
            (
                "top",
                "clamp(10px, anchor(center) - anchor-size(height) / 2, 100% - 40px)",
                "clamp(10px, anchor(center) - anchor-size(height) / 2, 100% - 40px)"
            ),
            ("top", "anchor-size(height)", "anchor-size(height)"),
            ("left", "anchor-size(width --tip, -10px)", "anchor-size(--tip width, -10px)"),
            ("top", "calc(anchor-size(height) * 2 + 4px)", "calc(anchor-size(height) * 2 + 4px)"),
            ("margin-left", "anchor-size(width)", "anchor-size(width)"),
            ("margin-top", "anchor-size(--tip height, -6px)", "anchor-size(--tip height, -6px)"),
            ("margin-left", "calc(anchor-size(width) / 2 + 4px)", "calc(anchor-size(width) / 2 + 4px)"),
            ("margin-bottom", "min(anchor-size(height), 40px)", "min(anchor-size(height), 40px)"),
            ("width", "calc(anchor-size(width) + 16px)", "calc(anchor-size(width) + 16px)"),
            (
                "height", "clamp(20px, anchor-size(--tip height, 40px), 120px)",
                "clamp(20px, anchor-size(--tip height, 40px), 120px)"
            ),
            (
                "inset", "calc(anchor(top) + 4px) anchor-size(width)",
                "calc(anchor(top) + 4px) anchor-size(width)"
            ),
            (
                "margin", "anchor-size(height) calc(anchor-size(width) / 2)",
                "anchor-size(height) calc(anchor-size(width) / 2)"
            ),
        ] {
            #expect(StyleSheet.supports("\(property): \(input)"), "\(property): \(input)")
            #expect(CSSParser.normalizedValue(input, for: property) == expected, "\(property): \(input)")
        }

        for (property, invalid) in [
            ("width", "calc(anchor(bottom) + 8px)"),
            ("margin-left", "anchor(left)"),
            ("margin-left", "calc(anchor(left) + 8px)"),
            ("margin", "anchor(top)"),
            ("padding-left", "anchor-size(width)"),
            ("padding-left", "calc(anchor-size(width) + 4px)"),
            ("font-size", "calc(anchor-size(width) + 4px)"),
            ("top", "calc(anchor(foo) + 8px)"),
            ("top", "calc(anchor(bottom, red) + 8px)"),
            ("top", "calc(anchor(bottom) * anchor(top))"),
            ("top", "calc(anchor(bottom) + 10)"),
            ("top", "calc(anchor(bottom) + 2deg)"),
            ("top", "calc(anchor(bottom) + 8px) extra"),
            ("top", "anchor(bottom) + 8px"),
            ("top", "anchor(bottom, calc(anchor(top) + 4px))"),
            ("width", "calc(anchor-size(left) + 8px)"),
            ("margin-left", "calc(anchor-size(width) * anchor-size(height))"),
            ("margin-left", "calc(anchor-size(width) + 5)"),
        ] {
            #expect(!StyleSheet.supports("\(property): \(invalid)"), "\(property): \(invalid)")
            #expect(CSSParser.normalizedValue(invalid, for: property) == nil, "\(property): \(invalid)")
        }
    }

    @Test("text-emphasis-skip validates keywords and combinations")
    func textEmphasisSkipValidation() {
        for valid in [
            "none",
            "spaces",
            "punctuation",
            "symbols",
            "narrow",
            "spaces punctuation",
            "punctuation spaces",
            "spaces punctuation symbols narrow",
            "SYMBOLS NARROW",
        ] {
            #expect(StyleSheet.supports("text-emphasis-skip: \(valid)"), "text-emphasis-skip: \(valid)")
        }
        for invalid in [
            "",
            "none spaces",
            "spaces spaces",
            "all",
            "invalid",
            "punctuation none",
        ] {
            #expect(!StyleSheet.supports("text-emphasis-skip: \(invalid)"), "text-emphasis-skip: \(invalid)")
        }
    }

    @Test(
        "oklch and oklab fast path matches ColorArguments across units, relative colors, none, and invalid syntax"
    )
    func oklchAndOklabFastPathParity() throws {
        let parser = ColorParser.standalone

        func expectParsedClose(
            _ actual: ParsedColor,
            _ expected: ParsedColor,
            tolerance: Double = 1e-12,
            _ label: String
        ) {
            #expect(actual.space == expected.space, "\(label): space")
            #expect(actual.missing == expected.missing, "\(label): missing")
            #expect(abs(actual.components.x - expected.components.x) <= tolerance, "\(label): c0")
            #expect(abs(actual.components.y - expected.components.y) <= tolerance, "\(label): c1")
            #expect(abs(actual.components.z - expected.components.z) <= tolerance, "\(label): c2")
            #expect(abs(actual.alpha - expected.alpha) <= tolerance, "\(label): alpha")
        }

        // Plain oklch numbers, percentages, angle units, compact slashes, and clamping.
        let plainLCH = try #require(parser.parsedColor("oklch(0.623 0.214 259.815)"))
        expectParsedClose(
            plainLCH,
            ParsedColor(space: .oklch, components: SIMD3(0.623, 0.214, 259.815), alpha: 1, missing: 0),
            "plain oklch"
        )
        let pctLCH = try #require(parser.parsedColor("oklch(50% 50% 180deg / 25%)"))
        expectParsedClose(
            pctLCH,
            ParsedColor(space: .oklch, components: SIMD3(0.5, 0.2, 180), alpha: 0.25, missing: 0),
            "percent oklch"
        )
        let radLCH = try #require(parser.parsedColor("oklch(0.7 0.1 3.141592653589793rad/0.5)"))
        expectParsedClose(
            radLCH,
            ParsedColor(space: .oklch, components: SIMD3(0.7, 0.1, 180), alpha: 0.5, missing: 0),
            tolerance: 1e-9,
            "rad oklch without space before slash"
        )
        let gradLCH = try #require(parser.parsedColor("oklch(0.7 0.1 200grad / 0.8)"))
        expectParsedClose(
            gradLCH,
            ParsedColor(space: .oklch, components: SIMD3(0.7, 0.1, 180), alpha: 0.8, missing: 0),
            "grad oklch"
        )
        let turnLCH = try #require(parser.parsedColor("oklch(0.7 0.1 0.5turn)"))
        expectParsedClose(
            turnLCH,
            ParsedColor(space: .oklch, components: SIMD3(0.7, 0.1, 180), alpha: 1, missing: 0),
            "turn oklch"
        )
        let clampedLCH = try #require(parser.parsedColor("oklch(1.5 -0.2 -30 / 2.5)"))
        expectParsedClose(
            clampedLCH,
            ParsedColor(space: .oklch, components: SIMD3(1, 0, 330), alpha: 1, missing: 0),
            "clamped negative oklch"
        )
        let sciLCH = try #require(parser.parsedColor("oklch(5e-1 1.5e-1 1.8e2 / 5e-1)"))
        expectParsedClose(
            sciLCH,
            ParsedColor(space: .oklch, components: SIMD3(0.5, 0.15, 180), alpha: 0.5, missing: 0),
            "scientific notation oklch"
        )
        let longFractionLCH = try #require(parser.parsedColor("oklch(0.5000000000000001 0.1 120)"))
        #expect(abs(longFractionLCH.components.x - 0.5) < 1e-12)

        // Plain oklab numbers, percentages, unclamped a/b, and compact slashes.
        let plainLab = try #require(parser.parsedColor("oklab(0.5 0.1 -0.1)"))
        expectParsedClose(
            plainLab,
            ParsedColor(space: .oklab, components: SIMD3(0.5, 0.1, -0.1), alpha: 1, missing: 0),
            "plain oklab"
        )
        let pctLab = try #require(parser.parsedColor("oklab(150% -150% 150%/-20%)"))
        expectParsedClose(
            pctLab,
            ParsedColor(space: .oklab, components: SIMD3(1, -0.6, 0.6), alpha: 0, missing: 0),
            "percent oklab unclamped a/b"
        )

        // Fallback cases: relative `from`, `none`, and `calc()`.
        let relLCH = try #require(parser.parsedColor("oklch(from #007ac2 calc(l + 0.1) c h / 0.75)"))
        #expect(relLCH.space == .oklch && abs(relLCH.alpha - 0.75) < 1e-6)
        let relLab = try #require(parser.parsedColor("oklab(from #007ac2 l a b / 50%)"))
        #expect(relLab.space == .oklab && abs(relLab.alpha - 0.5) < 1e-6)
        let noneLCH = try #require(parser.parsedColor("oklch(0.5 none 120 / none)"))
        #expect(noneLCH.missing == ((1 << 1) | (1 << 3)) && noneLCH.components.y == 0 && noneLCH.alpha == 0)
        let noneLab = try #require(parser.parsedColor("oklab(none 0.1 -0.1)"))
        #expect(noneLab.missing == (1 << 0) && noneLab.components.x == 0)
        let calcLCH = try #require(parser.parsedColor("oklch(calc(0.2 + 0.3) 0.1 calc(90deg + 30deg))"))
        expectParsedClose(
            calcLCH,
            ParsedColor(space: .oklch, components: SIMD3(0.5, 0.1, 120), alpha: 1, missing: 0),
            "calc oklch"
        )

        // Invalid syntax must return nil in both spaces.
        for invalid in [
            "oklch()",
            "oklch(0.5 0.2)",
            "oklch(0.5, 0.2, 120)",
            "oklch(0.5 0.2 50%)",
            "oklch(0.5 0.2 120px)",
            "oklch(0.5 0.2 120 0.5)",
            "oklch(0.5 0.2 120 /)",
            "oklch(0.5 0.2 120 / 0.5 / 0.5)",
            "oklch(0.5/0.2 120)",
            "oklch(1. 0.2 120)",
            "oklch(0.5 0.2 120 extra)",
            "oklab()",
            "oklab(0.5 0.1)",
            "oklab(0.5, 0.1, -0.1)",
            "oklab(0.5 0.1 -0.1 0.5)",
            "oklab(0.5 0.1 -0.1deg)",
            "oklab(0.5 0.1 -0.1 /)",
            "oklab(0.5 0.1 -0.1 / 0.5 extra)",
        ] {
            #expect(parseColor(invalid) == nil, "Expected invalid: \(invalid)")
        }
    }
}
