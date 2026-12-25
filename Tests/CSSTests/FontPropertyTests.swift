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
    ])
    func validValuesHaveOneSpelling(name: String, input: String, expected: String?) {
        #expect(CSSParser.normalizedValue(input, for: name) == expected)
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
