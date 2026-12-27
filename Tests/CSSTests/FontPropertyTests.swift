import CoreGraphics
import DOM
import Testing

@testable import CSS

@Suite("CSS font properties")
struct FontPropertyTests {
    @Test(arguments: [
        ("font-style", "OBLIQUE .25turn", "oblique 0.25turn"), ("font-style", "oblique 91deg", nil),
        ("font-style", "italic 5deg", nil), ("font-variant-caps", "small-caps unicase", nil),
        ("font-variant-ligatures", "no-contextual common-ligatures", "common-ligatures no-contextual"),
        ("font-variant-ligatures", "none contextual", nil),
        ("font-variant-numeric", "ordinal Tabular-Nums", "tabular-nums ordinal"),
        ("font-variant-numeric", "small-caps", nil), ("font-variant", "ruby sub jis78", "jis78 ruby sub"),
        ("font-variant", "normal ruby", nil), ("font-synthesis", "style weight", "weight style"),
        ("font-synthesis", "style style", nil), ("font-kerning", "None", "none"),
        (
            "font-feature-settings", "'tnum' on, \"liga\" off,'ss01' calc(1 + 1)",
            #""tnum", "liga" 0, "ss01" calc(2)"#
        ),
        ("font-feature-settings", "\"tnu\"", nil), ("font-feature-settings", "\"tnum\" -1", nil),
        ("font-feature-settings", "\"tnum\" 1.5", nil), ("font-feature-settings", "tnum", nil),
        ("font-variation-settings", "'wght' 1, \"GRAD\" -0.5", #""wght" 1, "GRAD" -0.5"#),
        ("font-variation-settings", "\"wght\"", nil),
        ("font-variant-alternates", "normal", "normal"),
        ("font-variant-alternates", "NORMAL", "normal"),
        ("font-variant-alternates", "historical-forms", "historical-forms"),
        ("font-variant-alternates", "STYLISTIC( MyAlt )", "stylistic(MyAlt)"),
        ("font-variant-alternates", "styleset( a , b )", "styleset(a, b)"),
        ("font-variant-alternates", "character-variant(c1, C2)", "character-variant(c1, C2)"),
        (
            "font-variant-alternates",
            "annotation(note) ornaments(leaf) swash(curl) historical-forms stylistic(alt)",
            "stylistic(alt) historical-forms swash(curl) ornaments(leaf) annotation(note)"
        ),
        (
            "font-variant",
            "small-caps stylistic(MyAlt) styleset(one, two)",
            "small-caps stylistic(MyAlt) styleset(one, two)"
        ),
        ("font-variant-alternates", "none", nil),
        ("font-variant-alternates", "normal stylistic(a)", nil),
        ("font-variant-alternates", "stylistic(a) stylistic(b)", nil),
        ("font-variant-alternates", "historical-forms historical-forms", nil),
        ("font-variant-alternates", "stylistic()", nil),
        ("font-variant-alternates", "stylistic(a, b)", nil),
        ("font-variant-alternates", "stylistic(a b)", nil),
        ("font-variant-alternates", "stylistic (a)", nil),
        ("font-variant-alternates", "stylistic(default)", nil),
        ("font-variant-alternates", "stylistic(initial)", nil),
        ("font-variant-alternates", "stylistic(123)", nil),
        ("font-variant-alternates", "styleset()", nil),
        ("font-variant-alternates", "styleset(a,)", nil),
        ("font-variant-alternates", "styleset(a, , b)", nil),
        ("font-variant-alternates", "styleset(a b)", nil),
        ("font-variant-alternates", "character-variant(a, inherit)", nil),
        ("font-variant-alternates", "stylistic(a) small-caps", nil),
    ])
    func validValuesHaveOneSpelling(name: String, input: String, expected: String?) {
        #expect(CSSParser.normalizedValue(input, for: name) == expected)
    }

    @Test func fontFeatureValuesAggregateAndEmitOpenTypeTags() throws {
        let sheet = StyleSheet(
            """
            @font-feature-values Alpha, "Beta Sans" {
              @stylistic { alt: 2; }
              @styleset { setA: 0 1 12 21; setB: 20; }
              @character-variant { cvSingle: 3; cvPair: 14 5; cvZero: 0; cvHigh: 100; }
              @swash { curl: 4; }
              @ornaments { leaf: 6; }
              @annotation { box: 7; }
            }
            @font-feature-values alpha {
              @stylistic { alt: 9; Alt: 3; }
            }
            @media (min-width: 600px) {
              @font-feature-values Alpha {
                @ornaments { leaf: 8; }
              }
            }
            @font-feature-values serif {
              @swash { bad: 1; }
            }
            """,
            viewportWidth: 400
        )
        let alternates = try #require(
            CSSFontVariantAlternate.parseList(
                "stylistic(alt) historical-forms styleset(setA, setB, missing) character-variant(cvSingle, cvPair, cvZero, cvHigh) swash(curl) ornaments(leaf) annotation(box)"
            )
        )
        #expect(
            sheet.fontFeatureValues.settings(for: alternates, family: "ALPHA") == [
                CSSFontSetting(tag: "salt", value: 9),
                CSSFontSetting(tag: "ss01", value: 1),
                CSSFontSetting(tag: "ss12", value: 1),
                CSSFontSetting(tag: "ss20", value: 1),
                CSSFontSetting(tag: "cv03", value: 1),
                CSSFontSetting(tag: "cv14", value: 5),
                CSSFontSetting(tag: "swsh", value: 4),
                CSSFontSetting(tag: "cswh", value: 4),
                CSSFontSetting(tag: "ornm", value: 6),
                CSSFontSetting(tag: "nalt", value: 7),
            ]
        )
        // Feature value names are case-sensitive.
        let upperAlt = try #require(CSSFontVariantAlternate.parseList("stylistic(Alt)"))
        #expect(
            sheet.fontFeatureValues.settings(for: upperAlt, family: "Alpha")
                == [CSSFontSetting(tag: "salt", value: 3)]
        )
        // Multi-word quoted families match unquoted names; generic families stay rejected.
        #expect(
            sheet.fontFeatureValues.settings(for: alternates, family: "Beta Sans").contains(
                CSSFontSetting(tag: "ornm", value: 6)
            )
        )
        #expect(sheet.fontFeatureValues.settings(for: alternates, family: "serif").isEmpty)
        #expect(sheet.fontFeatureValues.settings(for: alternates, family: "Other").isEmpty)

        let wide = sheet.resized(to: CGSize(width: 800, height: 400))
        let ornament = try #require(CSSFontVariantAlternate.parseList("ornaments(leaf)"))
        #expect(
            wide.fontFeatureValues.settings(for: ornament, family: "Alpha")
                == [CSSFontSetting(tag: "ornm", value: 8)]
        )
    }

    /// Browsers agree on 9, 10, 13, 16, 18, 24, 32 and 48px for the keywords, on a factor of 1.2 between
    /// `larger` and its parent, and on 13px for a lone `monospace` whose size derives from the default.
    @Test(arguments: [
        ("", "font-size:xx-small", 9), ("", "font-size:X-Small", 10), ("", "font-size:small", 13),
        ("font-size:20px", "font-size:medium", 16), ("", "font-size:large", 18),
        ("", "font-size:x-large", 24), ("", "font-size:xx-large", 32), ("", "font-size:xxx-large", 48),
        ("font-size:24px", "font-size:smaller", 20), ("font-size:20px", "font-size:larger", 24),
        ("font-size:large", "font-size:2em", 36), ("", "font:small serif", 13),
        ("--size:small", "font-size:var(--size)", 13), ("font-size:small", "font-size:initial", 16),
        ("", "font-family:monospace", 13), ("", "font-family:monospace, serif", 16),
        ("", "font-family:\"monospace\"", 16), ("font-size:small", "font-family:monospace", 12),
        ("font-size:200%", "font-family:monospace", 26), ("", "font:1.5em monospace", 19.5),
        ("font-family:monospace", "font-size:2em; font-family:serif", 32),
        ("font-family:monospace", "font-family:serif", 16), ("font-size:20px", "font-family:monospace", 20),
        ("font-size:20px", "font:2em monospace", 40), ("", "font:1rem monospace", 16),
        ("font-size:32px", "font-family:monospace; all:unset", 32),
        // A size from a substitution is a size of its own, even if it is the one of the parent.
        ("--size:16px", "font:var(--size) monospace", 16),
        ("--size:16px; font-size:medium", "font-size:var(--size); font-family:monospace", 16),
        ("", "font-size:var(--none); font-family:monospace", 13),
        ("font-size:small", "font-size:var(--none, initial); font-family:monospace", 13),
    ])
    func fontSizeKeywordsBecomeLengths(parent: String, child: String, expected: Double) throws {
        let sheet = StyleSheet("p { \(parent) } i { \(child) }", viewportWidth: 320)
        var style: ComputedStyle = [:]
        for tag in ["p", "i", "span"] {
            let parentSize = style["font-size"]
            style = sheet.style(for: Node(tag: tag), inheriting: style)
            absolutizeInheritedLengths(
                in: &style,
                parentFontSize: parentSize,
                rootFontSize: nil,
                viewport: .zero
            )
        }
        let size = try #require(CSSPropertyValue.primitive(style["font-size"] ?? "16px"))
        #expect(size.unit == "px")
        #expect(abs(size.number - expected) < 1e-9)
    }

    /// 75% of 20px / 1.2 is 12.5px. A metric of that size is 12px in other engines.
    @Test(arguments: [(20.0, 12.0), (28, 17), (36, 22), (44, 27)])
    func smallerDoesNotRoundMetricsUp(parent: Double, expected: Double) throws {
        let style = StyleSheet("i { font-size:smaller }", viewportWidth: 320).style(for: Node(tag: "i"))
        let lengths = CSSLength(fontSize: parent, viewport: .zero)
        let size = try #require(lengths.resolve(style["font-size"] ?? "", basis: 0))
        #expect((size * 0.75).rounded() == expected)
        #expect(abs(size - parent / 1.2) < 1e-9)
    }

    @Test(arguments: [
        ("red", "red"), (" RED ", "red"), ("#f80", "rgb(255, 136, 0)"), ("#123456", "rgb(18, 52, 86)"),
        // Missing digits and other characters are zeros.
        ("f00", "rgb(15, 0, 0)"), ("12345", "rgb(18, 52, 80)"), ("#g1h2i3", "rgb(1, 2, 3)"),
        // Each third drops its first digits down to eight, and then the zeros that all of them share.
        ("012034056", "rgb(18, 52, 86)"), ("", nil), ("transparent", nil),
    ])
    func legacyColorsAcceptAlmostAnyText(input: String, expected: String?) {
        #expect(legacyHTMLColor(input) == expected)
    }

    @Test func variationSettingsInterpolateOnlyBetweenTheSameAxes() {
        func middle(_ from: String, _ to: String) -> (String, Bool) {
            let name = "font-variation-settings"
            return (
                CSSInterpolation.interpolate(property: name, from: from, to: to, progress: 0.25),
                CSSInterpolation.canSmoothlyInterpolate(property: name, from: from, to: to)
            )
        }
        // The first weight has no effect, and the order of the axes does not matter.
        #expect(
            middle(#""wght" 9, "wght" 100, "GRAD" 0"#, #""GRAD" -1, "wght" 500"#)
                == (#""GRAD" -0.25, "wght" 200"#, true)
        )
        #expect(middle(#""wght" 100"#, #""GRAD" 1"#) == (#""wght" 100"#, false))
        #expect(middle("normal", #""wght" 100"#) == ("normal", false))
    }

    @Test func shorthandsSetAndResetInheritedLonghands() {
        let sheet = StyleSheet(
            """
            p { font-variant: small-caps no-contextual; font-kerning: none; font-synthesis: style }
            b { font-variant: slashed-zero }
            i { font: oblique 10deg 12px serif }
            """,
            viewportWidth: 320
        )
        let parent = sheet.style(for: Node(tag: "p"))
        #expect(parent["font-variant-caps"] == "small-caps")
        #expect(parent["font-variant-ligatures"] == "no-contextual")
        #expect(parent["font-synthesis-weight"] == "none")
        let plain = sheet.style(for: Node(tag: "span"), inheriting: parent)
        #expect(plain["font-variant-caps"] == "small-caps" && plain["font-kerning"] == "none")
        let variant = sheet.style(for: Node(tag: "b"), inheriting: parent)
        #expect(variant["font-variant-caps"] == nil && variant["font-kerning"] == "none")
        #expect(variant["font-variant-numeric"] == "slashed-zero")
        let reset = sheet.style(for: Node(tag: "i"), inheriting: parent)
        #expect(reset["font-style"] == "oblique 10deg")
        #expect(reset["font-variant-caps"] == nil && reset["font-kerning"] == nil)
        #expect(reset["font-synthesis-weight"] == "none")
    }

    @Test func fontFaceSourcesKeepUsableEntriesInOrder() {
        let sources = FontFaceSource.parse(
            """
            local(Some  Face), local("Other, Face"), url(a.eot) format("embedded-opentype"),
            url("b.woff2")format('WOFF2')tech(variations), url(c.ttf) tech(palettes), bogus(1), local(),
            url(d.ttf) format(truetype) extra, url(e.otf)
            """
        )
        #expect(
            sources == [.local("Some Face"), .local("Other, Face"), .url("b.woff2"), .url("e.otf")]
        )
    }

    @Test func unusableSourceDescriptorKeepsTheEarlierOne() {
        let faces = StyleSheet(
            """
            @font-face { font-family: A; src: url(a.ttf); src: url(a.svg) format("svg");
                font-style: oblique 20deg 10deg; font-variation-settings: "wght" 300 }
            @font-face { font-family: B; src: url(b.svg) format("svg") }
            """,
            viewportWidth: 320
        ).fontFaces
        #expect(faces.map(\.sources) == [[.url("a.ttf")]])
        #expect(faces.first?.style == .oblique(10...20))
        #expect(faces.first?.variations == [CSSFontSetting(tag: "wght", value: 300)])
    }

    /// CSS Fonts 4 §5.2: the order in which each style looks for a face.
    @Test func faceStylesRankByDistanceFromTheRequest() {
        let faces: [CSSFontFaceStyle] = [
            .normal, .italic, .oblique(5...5), .oblique(20...20), .oblique(-20 ... -20),
        ]
        func order(_ style: CSSFontStyle) -> [CSSFontFaceStyle] {
            faces.sorted { $0.rank(for: style) < $1.rank(for: style) }
        }
        #expect(order(.normal).first == .normal)
        #expect(order(.italic).prefix(2) == [.italic, .oblique(20...20)])
        #expect(order(.oblique(30)).prefix(2) == [.oblique(20...20), .oblique(5...5)])
        #expect(order(.oblique(6)).prefix(2) == [.oblique(5...5), .normal])
        #expect(order(.oblique(-30)).first == .oblique(-20 ... -20))
    }
}
