import CSS
import CoreText
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("Font features, variations and synthesis")
struct FontFeatureTests {
    private struct Run {
        let text: String
        let font: CTFont
        var baseline = 0.0

        var width: Double {
            let line = CTLineCreateWithAttributedString(
                attributedText(text, font: font, spacing: TextSpacing())
            )
            return CTLineGetTypographicBounds(line, nil, nil, nil)
        }
        var name: String { CTFontCopyPostScriptName(font) as String }
        var synthesis: FontSynthesis { fontSynthesis(of: font) ?? FontSynthesis() }
        func coordinate(_ tag: UInt32) -> Double? {
            (CTFontCopyVariation(font) as? [NSNumber: NSNumber])?[NSNumber(value: tag)]?.doubleValue
        }
    }

    private static let weightAxis: UInt32 = 0x7767_6874
    private static let gradeAxis: UInt32 = 0x4752_4144

    /// The painted runs, and the width that layout gave each `span` in document order.
    private func layout(_ html: String, css: String, web: String? = nil) throws -> (
        runs: [Run], widths: [Double]
    ) {
        let document = HTMLParser.parse(html)
        let data = try web.map { try Data(contentsOf: URL(fileURLWithPath: $0)) }
        let result = LayoutEngine(
            document,
            css: css,
            viewport: CGSize(width: 2000, height: 400),
            images: [:],
            fonts: data.map { ["Web": [$0]] } ?? [:]
        ).paint(scroll: 0)
        let runs = result.displayList.commands.compactMap { command -> Run? in
            guard case .text(let text, let font, _, let origin, _) = command else { return nil }
            return Run(text: text, font: font, baseline: origin.y)
        }
        let spans = document.descendants.filter { $0.tag == "span" }
        let widths = spans.compactMap { result.frames[ObjectIdentifier($0)].map { Double($0.width) } }
        return (runs, widths)
    }

    /// A variable font with proportional and tabular figures, an optical size and a custom axis.
    private static let variableFont = "/System/Library/Fonts/NewYork.ttf"
    private static let plainFont = "/System/Library/Fonts/Supplemental/Arial.ttf"

    @Test("Figure and kerning properties change widths on the element and in the font face")
    func features() throws {
        let cases = [
            ("", "", false), ("font-variant-numeric: tabular-nums", "", true),
            ("font-feature-settings: 'tnum'", "", true), ("", "font-feature-settings: 'tnum'", true),
            ("font-feature-settings: 'tnum' 0", "font-feature-settings: 'tnum'", false),
            ("font-feature-settings: 'tnum' 0; font-variant: tabular-nums", "", false),
        ]
        for (style, descriptors, isTabular) in cases {
            let widths = try layout(
                "<span>1111</span><br><span>0000</span>",
                css: """
                    @font-face { font-family: Web; src: url(a); \(descriptors) }
                    span { display: inline-block; font: 40px Web; \(style) }
                    """,
                web: Self.variableFont
            ).widths
            #expect((abs(widths[0] - widths[1]) < 0.1) == isTabular, "\(style) \(descriptors)")
        }
        let kerned = try layout(
            "<span>AV</span><span>A</span><span>V</span><span class=n>AV</span><span class=k>AV</span>",
            css: """
                span { font: 40px Arial; display: inline-block }
                .n { font-kerning: none } .k { font-feature-settings: 'kern' 0 }
                """
        ).widths
        let sum = kerned[1] + kerned[2]
        #expect(kerned[0] < sum - 1)
        #expect(abs(kerned[3] - sum) < 0.1 && abs(kerned[4] - sum) < 0.1)
    }

    @Test("text-rendering adjusts kerning and ligature defaults without overriding explicit font properties")
    func textRenderingDefaultsAndOverrides() throws {
        let result = try layout(
            """
            <span>A</span><span>V</span>
            <span class="auto">AV</span>
            <span class="geo">AV</span>
            <span class="speed">AV</span>
            <span class="legib">AV</span>
            <span class="speed-kern">AV</span>
            <span class="legib-nokern">AV</span>
            <span class="speed-liga">AV</span>
            <span class="legib-noliga">AV</span>
            <span class="speed-feat">AV</span>
            <span class="inherit-parent"><span class="inherit-child">AV</span></span>
            """,
            css: """
                span { font: 40px Arial; display: inline-block }
                .auto { text-rendering: auto }
                .geo { text-rendering: geometricPrecision }
                .speed { text-rendering: optimizeSpeed }
                .legib { text-rendering: optimizeLegibility }
                .speed-kern { text-rendering: optimizeSpeed; font-kerning: normal }
                .legib-nokern { text-rendering: optimizeLegibility; font-kerning: none }
                .speed-liga { text-rendering: optimizeSpeed; font-variant-ligatures: common-ligatures }
                .legib-noliga { text-rendering: optimizeLegibility; font-variant-ligatures: no-common-ligatures }
                .speed-feat { text-rendering: optimizeSpeed; font-feature-settings: 'kern' 1, 'liga' 1 }
                .inherit-parent { text-rendering: optimizeSpeed }
                """
        )
        let widths = result.widths
        let unkerned = widths[0] + widths[1]
        // Indices: 0=A, 1=V, 2=auto, 3=geo, 4=speed, 5=legib, 6=speed-kern, 7=legib-nokern,
        //          8=speed-liga, 9=legib-noliga, 10=speed-feat, 11=inherit-parent, 12=inherit-child
        #expect(widths[2] < unkerned - 1)
        #expect(widths[3] < unkerned - 1)
        #expect(abs(widths[4] - unkerned) < 0.1)
        #expect(widths[5] < unkerned - 1)
        #expect(widths[6] < unkerned - 1)
        #expect(abs(widths[7] - unkerned) < 0.1)
        #expect(abs(widths[8] - unkerned) < 0.1)
        #expect(widths[9] < unkerned - 1)
        #expect(widths[10] < unkerned - 1)
        #expect(abs(widths[12] - unkerned) < 0.1)

        // Verify OpenType feature precedence across text-rendering, font-kerning,
        // font-variant-ligatures, and font-feature-settings.
        func features(for css: String) -> [String: Int] {
            let style = StyleSheet("p { \(css) }", viewportWidth: 800).style(for: Node(tag: "p"))
            return StyledFont.resolvedFeatures(details: FontDetails(style: style))
        }
        #expect(features(for: "text-rendering: auto").isEmpty)
        #expect(features(for: "text-rendering: geometricPrecision").isEmpty)
        #expect(
            features(for: "text-rendering: optimizeSpeed")
                == ["kern": 0, "liga": 0, "clig": 0, "calt": 0]
        )
        #expect(
            features(for: "text-rendering: optimizeLegibility")
                == ["kern": 1, "liga": 1, "clig": 1, "calt": 1]
        )
        #expect(
            features(for: "text-rendering: optimizeSpeed; font-kerning: normal")
                == ["kern": 1, "liga": 0, "clig": 0, "calt": 0]
        )
        #expect(
            features(for: "text-rendering: optimizeLegibility; font-kerning: none")
                == ["kern": 0, "liga": 1, "clig": 1, "calt": 1]
        )
        #expect(
            features(for: "text-rendering: optimizeSpeed; font-variant-ligatures: common-ligatures")
                == ["kern": 0, "liga": 1, "clig": 1, "calt": 0]
        )
        #expect(
            features(for: "text-rendering: optimizeLegibility; font-variant-ligatures: no-common-ligatures")
                == ["kern": 1, "liga": 0, "clig": 0, "calt": 1]
        )
        #expect(
            features(for: "text-rendering: optimizeSpeed; font-feature-settings: 'kern' 1, 'liga' 1")
                == ["kern": 1, "liga": 1, "clig": 0, "calt": 0]
        )
    }

    @Test("Small capitals come from the font, or from reduced capitals that keep the document text")
    func smallCapitals() throws {
        func runs(_ style: String, _ text: String = "Straße 1") throws -> [Run] {
            try layout("<p>\(text)</p>", css: "p { font: 40px Arial; \(style) }").runs
        }
        func texts(_ runs: [Run]) -> [String] {
            runs.map { "\($0.text):\($0.synthesis.capitalScale == nil ? "" : "caps")" }
        }
        let small = try runs("font-variant: small-caps", "Straße")
        #expect(texts(small) == ["S:", "tra:caps", "ß:caps", "e:caps"])
        #expect(
            small[1].width
                == Run(text: "TRA", font: CTFontCreateCopyWithAttributes(small[0].font, 28, nil, nil)).width
        )
        // Two of the capitals that stand for one letter fit in three times their width.
        let letter = Run(text: "SS", font: CTFontCreateCopyWithAttributes(small[0].font, 28, nil, nil)).width
        for word in ["ßßßß", "xßßxß"] {
            let broken = try runs(
                "font-variant: small-caps; width: \(letter * 2.9)px; overflow-wrap: anywhere",
                word
            )
            #expect(broken.map(\.text).joined() == word)
            for line in Dictionary(grouping: broken, by: \.baseline).values {
                #expect(line.map(\.width).reduce(0, +) <= letter * 2.9, "\(word)")
            }
            #expect(Set(broken.map(\.baseline)).count == 2)
        }
        #expect(texts(try runs("font-variant-caps: all-small-caps", "Ab")) == ["Ab:caps"])
        #expect(texts(try runs("font-variant-caps: unicase", "Ab")) == ["A:caps", "b:"])
        #expect(texts(try runs("font-variant: small-caps; font-synthesis: weight style", "Ab")) == ["Ab:"])
        #expect(texts(try runs("font-feature-settings: 'smcp'", "Ab")) == ["Ab:"])

        let native = try layout(
            "<p>abc<b>abc</b></p>",
            css: "p { font: 40px Hoefler Text } b { font-weight: 400; font-variant: small-caps }"
        ).runs
        #expect(native.allSatisfy { $0.synthesis == FontSynthesis() })
        #expect(native[0].width != native[1].width)
        // Only the capital letter of a unicase text becomes a small capital.
        let mixed = try layout(
            "<p>A1b</p>",
            css: "p { font: 40px system-ui; font-variant: unicase }"
        ).runs
        #expect(mixed.map(\.text) == ["A", "1b"])
        #expect(mixed[0].width < Run(text: "A", font: mixed[1].font).width)
        #expect(mixed.allSatisfy { $0.synthesis == FontSynthesis() })
    }

    @Test("Missing styles are synthesized unless the page forbids it")
    func synthesis() throws {
        let web = "@font-face { font-family: Web; src: url(a) } p { font: 40px Web }"
        let html = "<p>x<em>x</em><strong>x</strong><i style='font-weight:599'>x</i></p>"
        let runs = try layout(html, css: web, web: Self.plainFont).runs
        #expect(runs.map { $0.synthesis.slant > 0.2 } == [false, true, false, true])
        #expect(runs.map { $0.synthesis.boldness > 1 } == [false, false, true, false])
        #expect(Set(runs.map(\.width)).count == 1)
        let plain = try layout(html, css: web + "p { font-synthesis: none }", web: Self.plainFont).runs
        #expect(plain.allSatisfy { $0.synthesis == FontSynthesis() })
        let angled = try layout(
            "<p>x</p>",
            css: web + "p { font-style: oblique 45deg }",
            web: Self.plainFont
        ).runs
        #expect(abs(angled[0].synthesis.slant - 1) < 0.001)
        // A face that claims the style is not changed again.
        let claimed = try layout(
            html,
            css: """
                @font-face { font-family: Web; src: url(a); font-style: italic; font-weight: 700 }
                p { font: 40px Web }
                """,
            web: Self.plainFont
        ).runs
        #expect(claimed.allSatisfy { $0.synthesis.slant == 0 && $0.synthesis.boldness == 0 })

        // Settings that make a matched bold face lighter do not call for another one.
        let light = "font-weight: 700; font-variation-settings: 'wght' 300"
        for (descriptors, isBold) in [
            ("", false), ("font-weight: 100 900", false), ("font-weight: 400", true),
        ] {
            let web = "@font-face { font-family: Web; src: url(a); \(descriptors) }"
            let runs = try layout(
                "<p>x</p>",
                css: web + "p { font: 40px Web; \(light) }",
                web: Self.variableFont
            ).runs
            #expect(runs.map { $0.synthesis.boldness > 0 } == [isBold], "\(descriptors)")
        }
        #expect(
            try layout("<p>x</p>", css: "p { font: 40px system-ui; \(light) }").runs[0].synthesis
                == FontSynthesis()
        )

        let system = try layout(
            "<p style='font-style:oblique'>x</p>",
            css: "p { font: 40px Helvetica Neue }"
        ).runs
        #expect(system[0].name == "HelveticaNeue-Italic" && system[0].synthesis.slant == 0)
    }

    @Test("Variation settings of the element override the font face and the other properties")
    func variations() throws {
        func run(_ style: String, _ descriptors: String = "") throws -> Run {
            try #require(
                layout(
                    "<p>Hamburg</p>",
                    css: """
                        @font-face { font-family: Web; src: url(a); \(descriptors) }
                        p { font: 40px Web; \(style) }
                        """,
                    web: Self.variableFont
                ).runs.first
            )
        }
        #expect(try run("font-weight: 650").coordinate(Self.weightAxis) == 650)
        let grade = try run("font-variation-settings: 'GRAD' 1, 'wght' 900")
        #expect(grade.coordinate(Self.gradeAxis) == 1 && grade.coordinate(Self.weightAxis) == 900)
        let descriptor = "font-variation-settings: 'wght' 900"
        #expect(try run("", descriptor).coordinate(Self.weightAxis) == 900)
        #expect(try run("font-variation-settings: 'wght' 500", descriptor).coordinate(Self.weightAxis) == 500)
        #expect(try run("font-weight: 300", descriptor).width > run("font-weight: 300").width)
        #expect(try run("font-optical-sizing: none").width != run("").width)
    }

    @Test("System families match by width, style and weight, and by PostScript name")
    func systemFaces() {
        let book = FontBook(fonts: [:])
        func run(_ family: String, weight: Double = 400, width: Double = 100, style: CSSFontStyle = .normal)
            -> Run
        {
            let request = FontRequest(family: family, size: 40, weight: weight, width: width, style: style)
            return Run(text: "Hamburg", font: book.cascade(for: request).primary)
        }
        let widths = [400.0, 450, 510, 600].map { run("system-ui", weight: $0).width }
        #expect(widths == widths.sorted() && Set(widths).count == 4)
        #expect(run("Helvetica Neue", weight: 300).name == "HelveticaNeue-Light")
        #expect(run("Helvetica Neue", weight: 900, width: 75).name == "HelveticaNeue-CondensedBlack")
        // The weight traits of this family are not in the order of its weights.
        for (weight, name) in [(100.0, "Thin"), (200, "ExtraLight"), (300, "Light")] {
            #expect(run("Noto Sans Kannada", weight: weight).name == "NotoSansKannada-" + name)
        }
        #expect(run("helveticaneue-light").name == "HelveticaNeue-Light")
        #expect(run("HelveticaNeue-Light", weight: 700).name == "HelveticaNeue-Bold")
        #expect(run("Arial-BoldMT", style: .italic).name == "Arial-ItalicMT")
    }

    @Test("font-variant-alternates resolves @font-feature-values per family without leaking across FontBooks")
    func fontVariantAlternatesResolution() throws {
        func openTypeFeatures(of font: CTFont) -> [String: Int] {
            let entries =
                CTFontCopyAttribute(font, kCTFontFeatureSettingsAttribute)
                as? [[CFString: Any]] ?? []
            var result: [String: Int] = [:]
            for entry in entries {
                if let tag = entry[kCTFontOpenTypeFeatureTag] as? String,
                    let value = entry[kCTFontOpenTypeFeatureValue] as? Int
                {
                    result[tag] = value
                }
            }
            return result
        }

        let sheet = StyleSheet(
            """
            @font-feature-values "Avenir Next" {
              @stylistic { alt: 2; }
              @styleset { set: 1 3; }
              @character-variant { cv: 5 2; }
              @swash { curl: 4; }
              @ornaments { leaf: 2; }
              @annotation { box: 7; }
            }
            @media (min-width: 500px) {
              @font-feature-values "Avenir Next" {
                @ornaments { leaf: 5; }
              }
            }
            p {
              font-family: "Avenir Next";
              font-variant-alternates: stylistic(alt) historical-forms styleset(set) character-variant(cv) swash(curl) ornaments(leaf) annotation(box);
            }
            .override {
              font-feature-settings: 'salt' 0, 'swsh' 0;
            }
            """,
            viewportWidth: 320
        )
        let style = sheet.style(for: Node(tag: "p"))
        let details = try #require(FontDetails(style: style))
        #expect(
            StyledFont.resolvedFeatures(
                details: details.resolvingAlternates(for: "Avenir Next", using: sheet.fontFeatureValues)
            ) == [
                "hist": 1, "salt": 2, "ss01": 1, "ss03": 1, "cv05": 2,
                "swsh": 4, "cswh": 4, "ornm": 2, "nalt": 7,
            ]
        )
        #expect(
            StyledFont.resolvedFeatures(
                details: details.resolvingAlternates(for: "Other", using: sheet.fontFeatureValues)
            ) == ["hist": 1]
        )

        let overrideStyle = sheet.style(for: Node(tag: "p", attributes: ["class": "override"]))
        let overrideDetails = try #require(FontDetails(style: overrideStyle))
        let overridden = StyledFont.resolvedFeatures(
            details: overrideDetails.resolvingAlternates(
                for: "Avenir Next",
                using: sheet.fontFeatureValues
            )
        )
        #expect(overridden["salt"] == 0 && overridden["swsh"] == 0 && overridden["cswh"] == 4)

        // Separate FontBooks sharing the global SystemFontCache must resolve independently.
        // Avenir Next exposes OpenType `ornm`, so CoreText retains the attached tag and value.
        let otherSheet = StyleSheet(
            "@font-feature-values \"Avenir Next\" { @ornaments { leaf: 8; } }",
            viewportWidth: 320
        )
        let request = FontRequest(style: style, size: 16)
        let firstFont = FontBook(fonts: [:], featureValues: sheet.fontFeatureValues)
            .cascade(for: request).primary
        let secondFont = FontBook(fonts: [:], featureValues: otherSheet.fontFeatureValues)
            .cascade(for: request).primary
        #expect(openTypeFeatures(of: firstFont)["ornm"] == 2)
        #expect(openTypeFeatures(of: secondFont)["ornm"] == 8)
        #expect(openTypeFeatures(of: secondFont)["ss01"] == nil)

        // Crossing a @media boundary in LayoutEngine.resize refreshes active @font-feature-values.
        let engine = LayoutEngine(
            HTMLParser.parse("<p>Abc</p>"),
            css: """
                @font-feature-values "Avenir Next" { @ornaments { leaf: 2; } }
                @media (min-width: 500px) {
                  @font-feature-values "Avenir Next" { @ornaments { leaf: 5; } }
                }
                p { font: 16px "Avenir Next"; font-variant-alternates: ornaments(leaf); }
                """,
            viewport: CGSize(width: 320, height: 200),
            images: [:],
            fonts: [:]
        )
        func firstRunFeatures(_ layout: LayoutEngine) throws -> [String: Int] {
            let font = try #require(
                layout.paint(scroll: 0).displayList.commands.compactMap { command -> CTFont? in
                    guard case .text(_, let font, _, _, _) = command else { return nil }
                    return font
                }.first
            )
            return openTypeFeatures(of: font)
        }
        #expect(try firstRunFeatures(engine)["ornm"] == 2)
        engine.resize(to: CGSize(width: 600, height: 200))
        #expect(try firstRunFeatures(engine)["ornm"] == 5)

        // PreparedLayout built from a sheet parsed at a different viewport uses the resized media state.
        let narrowSheet = StyleSheet(
            """
            @font-feature-values "Avenir Next" { @ornaments { leaf: 2; } }
            @media (min-width: 500px) {
              @font-feature-values "Avenir Next" { @ornaments { leaf: 5; } }
            }
            p { font: 16px "Avenir Next"; font-variant-alternates: ornaments(leaf); }
            """,
            viewportWidth: 320
        )
        let prepared = PreparedLayout(
            HTMLParser.parse("<p>Abc</p>"),
            sheet: narrowSheet,
            viewport: CGSize(width: 600, height: 200),
            fontSources: [],
            scale: 1,
            scrollbarStyle: .overlay,
            scrollOffsets: ElementScrollOffsets()
        )
        let preparedEngine = LayoutEngine(prepared)
        #expect(try firstRunFeatures(preparedEngine)["ornm"] == 5)
    }
}
