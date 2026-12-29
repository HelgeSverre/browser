import AppKit
import CSS
import CoreText
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("CSS font resolution")
struct FontsTests {
    @Test("Pending ASCII faces request again after layout drains demand")
    func pendingASCIIFontDemandCanRepeat() throws {
        let sheet = StyleSheet(
            "@font-face { font-family: Pending; src: url(pending.woff2) }",
            viewportWidth: 320
        )
        let face = try #require(sheet.fontFaces.first)
        let fonts = FontBook(
            sources: [FontSource(rule: face, pending: "pending.woff2")],
            viewport: CGSize(width: 320, height: 80)
        )
        let cascade = fonts.cascade(for: FontRequest(family: "Pending", size: 16))

        cascade.forEachRun(in: "AAA") { _, _ in }
        #expect(fonts.demand.sources == ["pending.woff2"])
        fonts.demand.sources.removeAll()

        cascade.forEachRun(in: "AAA") { _, _ in }
        #expect(fonts.demand.sources == ["pending.woff2"])
    }

    @Test("CSS font-family parser retains quoted commas and removes quotes")
    func parsesFamilyList() {
        #expect(
            cssFontFamilies("'Example, Sans', Menlo, system-ui") == [
                "Example, Sans", "Menlo", "system-ui",
            ]
        )
    }

    @Test("Unicode range descriptors normalize token boundaries and scalar ranges")
    func serializesUnicodeRanges() throws {
        #expect(FontFaceRule.serializedUnicodeRange("u+0041, U+4?") == "U+41, U+40-4F")
        #expect(FontFaceRule.serializedUnicodeRange("u/**/+/**/a/**/?") == "U+A0-AF")
        #expect(FontFaceRule.serializedUnicodeRange("u+1e-20") == "U+1E-20")
        #expect(FontFaceRule.serializedUnicodeRange("U+10FFFF") == "U+10FFFF")
        #expect(FontFaceRule.serializedUnicodeRange("u+110000") == nil)
        #expect(FontFaceRule.serializedUnicodeRange("u +41") == nil)

        let face = try #require(
            StyleSheet(
                "@font-face { font-family: Example; src: url(example.woff2); unicode-range: U+0041-0042 }",
                viewportWidth: 320
            ).fontFaces.first
        )
        #expect(face.unicodeRange?.contains(0x41) == true)
        #expect(face.unicodeRange?.contains(0x43) == false)
    }

    @Test("generic monospace resolves to a usable font")
    func resolvesGeneric() {
        let font = FontBook(fonts: [:]).font(family: "monospace", size: 17, weight: 400, italic: false)
        #expect(CTFontGetSize(font) == 17)
        #expect((CTFontCopyFamilyName(font) as String) != "LastResort")
    }

    @Test("a missing family moves through fallback list")
    func fallsBack() throws {
        let font = FontBook(fonts: [:]).font(
            family: "Definitely Missing Browser Face, Menlo",
            size: 13,
            weight: 700,
            italic: true
        )
        #expect(CTFontGetSize(font) == 13)
        #expect((CTFontCopyFamilyName(font) as String) == "Menlo")
        #expect(CTFontGetSymbolicTraits(font).contains([.traitBold, .traitItalic]))

        let book = FontBook(fonts: [:])
        let defaultFont = book.font(family: "serif", size: 16, weight: 400, italic: false)
        let defaultFamily = CTFontCopyFamilyName(defaultFont) as String
        for missing in ["Missing Font", "Missing One, Missing Two", ""] {
            let resolved = book.font(family: missing, size: 16, weight: 400, italic: false)
            #expect((CTFontCopyFamilyName(resolved) as String) == defaultFamily)
            #expect(CTFontGetSize(resolved) == 16)
        }

        // Layout and painting use the default font metrics for missing families and unloaded @font-face rules.
        func renderedRun(_ properties: String, extra: String = "") throws -> (family: String, width: Double) {
            let doc = HTMLParser.parse("<!doctype html><p>mmmm</p>")
            let engine = LayoutEngine(
                doc,
                css:
                    "body { margin:0 } \(extra) p { margin:0; display:inline-block; font-size:16px; \(properties) }",
                viewport: CGSize(width: 200, height: 60),
                images: [:],
                fonts: [:]
            )
            let p = try #require(doc.descendants.first { $0.tag == "p" })
            let painted = engine.paint(scroll: 0)
            let frame = try #require(painted.frames[ObjectIdentifier(p)])
            let family = try #require(
                painted.displayList.commands.compactMap { command -> String? in
                    if case .text(_, let font, _, _, _) = command {
                        return CTFontCopyFamilyName(font) as String
                    }
                    return nil
                }.first
            )
            return (family, frame.width)
        }
        let baseline = try renderedRun("")
        let singleMissing = try renderedRun("font-family: 'No Such Family'")
        let multiMissing = try renderedRun("font-family: 'No Such One', 'No Such Two'")
        let unloadedFace = try renderedRun(
            "font-family: Unloaded",
            extra: "@font-face { font-family: Unloaded; src: url(missing.woff2) }"
        )
        #expect(singleMissing.family == baseline.family)
        #expect(singleMissing.width == baseline.width)
        #expect(multiMissing.family == baseline.family)
        #expect(multiMissing.width == baseline.width)
        #expect(unloadedFace.family == baseline.family)
        #expect(unloadedFace.width == baseline.width)
    }

    @Test("system UI aliases use native macOS weights at the requested CSS size")
    func resolvesSystemUI() {
        let book = FontBook(fonts: [:])
        for (family, weight, nativeWeight) in [
            ("system-ui", 400.0, NSFont.Weight.regular), ("BlinkMacSystemFont", 700.0, .bold),
            ("Absent Family, ui-sans-serif", 700.0, .bold),
        ] {
            let font = book.font(family: family, size: 15, weight: weight, italic: false)
            let expected = NSFont.systemFont(ofSize: 15, weight: nativeWeight)
            #expect(CTFontGetSize(font) == 15)
            #expect(
                CTFontCopyPostScriptName(font) as String == CTFontCopyPostScriptName(expected as CTFont)
                    as String
            )
        }
    }

    @Test("Composite faces follow Unicode ranges, source order and family fallback")
    func compositeFaceCoverage() throws {
        let layout = LayoutEngine(
            HTMLParser.parse("<p>aa0bZa</p>"),
            css: """
                @font-face { font-family: Sample; src: url(a); unicode-range: U+0061-0062 }
                @media (min-width: 300px) {
                    @font-face { font-family: Sample; src: url(b); unicode-range: U+003?, u+62 }
                }
                p { font-family: Sample, Times }
                """,
            viewport: CGSize(width: 320, height: 100),
            images: [:],
            fonts: ["Sample": try [face("Menlo"), face("Arial")]]
        )
        func runs() -> [String] {
            layout.paint(scroll: 0).displayList.commands.compactMap { command in
                guard case .text(let text, let font, _, _, _) = command else { return nil }
                return "\(text) \(CTFontCopyFamilyName(font))"
            }
        }
        #expect(runs() == ["aa Menlo", "0b Arial", "Z Times", "a Menlo"])
        layout.resize(to: CGSize(width: 280, height: 100))
        #expect(runs() == ["aa Menlo", "0 Times", "b Menlo", "Z Times", "a Menlo"])
    }

    private func face(_ family: String) throws -> Data {
        let font = CTFontCreateWithName(family as CFString, 16, nil)
        let url = try #require(CTFontCopyAttribute(font, kCTFontURLAttribute) as? URL)
        return try Data(contentsOf: url)
    }

    @Test("Font face descriptors scale the glyphs and replace the metrics of the font")
    func metricOverrides() throws {
        let document = HTMLParser.parse("<p>a</p>")
        let layout = LayoutEngine(
            document,
            css: """
                @font-face { font-family: Sample; src: url(a); size-adjust: 200%; ascent-override: 100%;
                    descent-override: 50%; line-gap-override: 0% }
                p { font: 10px Sample }
                """,
            viewport: CGSize(width: 320, height: 100),
            images: [:],
            fonts: ["Sample": try [face("Menlo")]]
        )
        let result = layout.paint(scroll: 0)
        let paragraph = try #require(document.descendants.first { $0.tag == "p" })
        #expect(result.frames[ObjectIdentifier(paragraph)]?.height == 30)
        let sizes = result.displayList.commands.compactMap { command -> CGFloat? in
            guard case .text(_, let font, _, _, _) = command else { return nil }
            return CTFontGetSize(font)
        }
        #expect(sizes == [20])
    }

    @Test("Width matching prefers narrower faces through normal, then wider faces, before weight")
    func selectsStaticWidth() throws {
        let layout = LayoutEngine(
            HTMLParser.parse("<p>a<span>b</span></p>"),
            css: """
                @font-face { font-family: Example; src: url(a); font-width: condensed; font-weight: bold }
                @font-face { font-family: Example; src: url(b); font-stretch: 105% }
                p { font-family: Example }
                span { font-width: 101% }
                """,
            viewport: CGSize(width: 320, height: 100),
            images: [:],
            fonts: ["Example": try [face("Menlo"), face("Arial")]]
        )
        var families: [String: String] = [:]
        for case .text(let text, let font, _, _, _) in layout.paint(scroll: 0).displayList.commands {
            families[text] = CTFontCopyFamilyName(font) as String
        }
        #expect(families == ["a": "Menlo", "b": "Arial"])
    }

    @Test("A variable face applies width and weight together within the matched descriptor ranges")
    func selectsVariableWeight() throws {
        let system = NSFont.systemFont(ofSize: 15) as CTFont
        let url = try #require(CTFontCopyAttribute(system, kCTFontURLAttribute) as? URL)
        let data = try Data(contentsOf: url)
        let layout = LayoutEngine(
            HTMLParser.parse("<p>a<span>b</span></p><p>c<i>d</i><em>e</em><small>f</small></p>"),
            css: """
                @font-face { font-family: 'Test Face'; src: url(a); font-stretch: 90% expanded }
                @font-face { font-family: 'Test Face'; src: url(a); font-width: condensed; font-weight: 300 500 }
                p { font: 350.5 19px 'Test Face' }
                span { font-weight: bolder }
                p + p { font-weight: 625 }
                i { font-stretch: 117.5%; font-style: normal }
                em { font-width: 85%; font-style: normal }
                small { font-size: 13px }
                """,
            viewport: CGSize(width: 320, height: 100),
            images: [:],
            fonts: ["Test Face": [data, data]]
        )
        let weightAxis = NSNumber(value: UInt32(0x7767_6874))
        let widthAxis = NSNumber(value: UInt32(0x7764_7468))
        var weights: [String: Double] = [:]
        var widths: [String: Double] = [:]
        var advances: [String: Double] = [:]
        for case .text(let text, let font, _, _, _) in layout.paint(scroll: 0).displayList.commands {
            #expect(CTFontGetSize(font) == (text == "f" ? 13 : 19))
            let coordinates = try #require(CTFontCopyVariation(font) as? [NSNumber: NSNumber])
            weights[text] = coordinates[weightAxis]?.doubleValue
            widths[text] = coordinates[widthAxis]?.doubleValue ?? 100
            let line = CTLineCreateWithAttributedString(
                attributedText("Melon", font: font, spacing: TextSpacing())
            )
            advances[text] = CTLineGetTypographicBounds(line, nil, nil, nil)
        }
        #expect(weights == ["a": 350.5, "b": 700, "c": 625, "d": 625, "e": 500, "f": 625])
        #expect(widths == ["a": 100, "b": 100, "c": 100, "d": 117.5, "e": 75, "f": 100])
        let normal = try #require(advances["c"])
        let condensed = try #require(advances["e"])
        let expanded = try #require(advances["d"])
        #expect(condensed < normal && normal < expanded)
    }

    @Test("system font cache preserves identity across FontBooks without leaking page faces")
    func systemFontCacheKeepsPageFacesPrivate() throws {
        let firstBook = FontBook(fonts: ["Helvetica": [try face("Menlo")]])
        let secondBook = FontBook(fonts: [:])
        let thirdBook = FontBook(fonts: [:])

        let pageOverridden = firstBook.font(family: "Helvetica", size: 16, weight: 400, italic: false)
        let systemFromSecond = secondBook.font(family: "Helvetica", size: 16, weight: 400, italic: false)
        let systemFromThird = thirdBook.font(family: "Helvetica", size: 16, weight: 400, italic: false)

        #expect((CTFontCopyFamilyName(pageOverridden) as String) == "Menlo")
        #expect((CTFontCopyFamilyName(systemFromSecond) as String) == "Helvetica")
        #expect(systemFromSecond === systemFromThird)

        let uiFromSecond = secondBook.font(family: "system-ui", size: 15, weight: 600, italic: false)
        let uiFromThird = thirdBook.font(family: "BlinkMacSystemFont", size: 15, weight: 600, italic: false)
        #expect(uiFromSecond === uiFromThird)

        for family in ["Menlo", "Helvetica"] {
            let fallback = secondBook.font(
                family: "-apple-system, " + family,
                size: 15,
                weight: 600,
                italic: false
            )
            let ui = thirdBook.font(family: "system-ui, " + family, size: 15, weight: 600, italic: false)
            #expect(CTFontCopyFamilyName(fallback) as String == family)
            #expect(ui === uiFromSecond)
        }

        let missingFallbackA = secondBook.font(
            family: "Nonexistent Platform Face, Menlo",
            size: 14,
            weight: 400,
            italic: false
        )
        let missingFallbackB = thirdBook.font(
            family: "Nonexistent Platform Face, Menlo",
            size: 14,
            weight: 400,
            italic: false
        )
        #expect((CTFontCopyFamilyName(missingFallbackA) as String) == "Menlo")
        #expect(missingFallbackA === missingFallbackB)
    }

    @Test("Font and line-height relative units use actual CoreText and computed line-height metrics")
    func fontAndLineHeightUnitsUseRealMetrics() throws {
        let book = FontBook(fonts: [:])
        let menlo = book.font(family: "Menlo", size: 20, weight: 400, italic: false)
        let times = book.font(family: "Times", size: 20, weight: 400, italic: false)
        func zeroWidth(_ font: CTFont) -> CGFloat {
            var zero: UniChar = 48
            var glyph: CGGlyph = 0
            CTFontGetGlyphsForCharacters(font, &zero, &glyph, 1)
            return CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, nil, 1)
        }
        let document = HTMLParser.parse(
            """
            <div id="parent">
              <div id="lh"></div>
              <div id="rlh"></div>
              <div id="lh-inherit"></div>
              <div id="ex-m"></div>
              <div id="cap-m"></div>
              <div id="ch-m"></div>
              <div id="ex-t"></div>
              <div id="cap-t"></div>
              <div id="ch-t"></div>
              <div id="rex"></div>
              <div id="rcap"></div>
              <div id="rch"></div>
              <div id="ic"></div>
              <div id="ric"></div>
              <div id="fs-ex"></div>
            </div>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                html { font: 20px/30px Menlo }
                body { margin: 0 }
                #parent { font: 20px/32px Menlo }
                #lh { width: 2lh }
                #rlh { width: 2rlh }
                #lh-inherit { line-height: 2lh; height: 1lh }
                #ex-m { font: 20px Menlo; width: 10ex }
                #cap-m { font: 20px Menlo; width: 10cap }
                #ch-m { font: 20px Menlo; width: 10ch }
                #ex-t { font: 20px Times; width: 10ex }
                #cap-t { font: 20px Times; width: 10cap }
                #ch-t { font: 20px Times; width: 10ch }
                #rex { font: 10px Times; width: 10rex }
                #rcap { font: 10px Times; width: 10rcap }
                #rch { font: 10px Times; width: 10rch }
                #ic { font: 20px Menlo; width: 10ic }
                #ric { font: 10px Times; width: 10ric }
                #fs-ex { font-size: 2ex; width: 10em }
                """,
            viewport: CGSize(width: 800, height: 600)
        )
        func frame(_ id: String) throws -> CGRect {
            let node = try #require(document.descendants.first { $0["id"] == id })
            return try #require(result.frames[ObjectIdentifier(node)])
        }
        #expect((try frame("lh")).width == 64)
        #expect((try frame("rlh")).width == 60)
        // line-height: 2lh resolves against parent's 32px line-height (64px) without circularity.
        #expect((try frame("lh-inherit")).height == 64)

        let menloEx = Double(CTFontGetXHeight(menlo) * 10)
        let menloCap = Double(CTFontGetCapHeight(menlo) * 10)
        let menloCh = Double(zeroWidth(menlo) * 10)
        let timesEx = Double(CTFontGetXHeight(times) * 10)
        let timesCap = Double(CTFontGetCapHeight(times) * 10)
        let timesCh = Double(zeroWidth(times) * 10)

        #expect(abs(Double((try frame("ex-m")).width) - menloEx) < 0.05)
        #expect(abs(Double((try frame("cap-m")).width) - menloCap) < 0.05)
        #expect(abs(Double((try frame("ch-m")).width) - menloCh) < 0.05)
        #expect(abs(Double((try frame("ex-t")).width) - timesEx) < 0.05)
        #expect(abs(Double((try frame("cap-t")).width) - timesCap) < 0.05)
        #expect(abs(Double((try frame("ch-t")).width) - timesCh) < 0.05)
        #expect(abs(menloEx - timesEx) > 1)
        #expect(abs(menloCh - timesCh) > 1)
        #expect(menloCap > menloEx)

        // Root-relative units follow html's 20px Menlo even inside a 10px Times child.
        #expect(abs(Double((try frame("rex")).width) - menloEx) < 0.05)
        #expect(abs(Double((try frame("rcap")).width) - menloCap) < 0.05)
        #expect(abs(Double((try frame("rch")).width) - menloCh) < 0.05)

        // Menlo lacks U+6C34, so ic/ric fall back to 1em (200px for 10ic/10ric at 20px).
        #expect(abs(Double((try frame("ic")).width) - 200) < 0.05)
        #expect(abs(Double((try frame("ric")).width) - 200) < 0.05)

        // font-size: 2ex resolves against parent's real x-height (2 * xHeight * 10).
        let fsEx = Double((try frame("fs-ex")).width)
        #expect(abs(fsEx - 2 * menloEx) < 0.1, "fsEx=\(fsEx), expected=\(2 * menloEx)")
    }

    @Test("CJK language tags select distinct system fallback fonts without fragmenting non-CJK caches")
    func cjkLanguageFallbackSelection() throws {
        func fallbackFamily(_ text: String, font: CTFont) throws -> String {
            let line = CTLineCreateWithAttributedString(
                NSAttributedString(
                    string: text,
                    attributes: [kCTFontAttributeName as NSAttributedString.Key: font]
                )
            )
            let runs = CTLineGetGlyphRuns(line) as NSArray
            let run = try #require(runs.firstObject as! CTRun?)
            let used = try #require(
                (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as! CTFont?
            )
            return CTFontCopyFamilyName(used) as String
        }

        // Cache bucket normalization keeps non-CJK tags collapsed to nil.
        #expect(FontRequest.cjkLanguageBucket(nil) == nil)
        #expect(FontRequest.cjkLanguageBucket("en-US") == nil)
        #expect(FontRequest.cjkLanguageBucket("fr") == nil)
        #expect(FontRequest.cjkLanguageBucket("ja-JP") == "ja")
        #expect(FontRequest.cjkLanguageBucket("ko-KR") == "ko")
        #expect(FontRequest.cjkLanguageBucket("zh") == "zh-Hans")
        #expect(FontRequest.cjkLanguageBucket("zh-CN") == "zh-Hans")
        #expect(FontRequest.cjkLanguageBucket("zh-SG") == "zh-Hans")
        #expect(FontRequest.cjkLanguageBucket("zh-Hans-HK") == "zh-Hans")
        #expect(FontRequest.cjkLanguageBucket("zh-TW") == "zh-Hant")
        #expect(FontRequest.cjkLanguageBucket("zh-Hant") == "zh-Hant")
        #expect(FontRequest.cjkLanguageBucket("zh-HK") == "zh-HK")
        #expect(FontRequest.cjkLanguageBucket("zh-MO") == "zh-HK")

        let book = FontBook(fonts: [:])
        let plain = book.cascade(for: FontRequest(family: "sans-serif", size: 16)).primary
        let english = book.cascade(for: FontRequest(family: "sans-serif", size: 16, language: "en-US"))
            .primary
        #expect(plain === english)

        let hans = book.cascade(for: FontRequest(family: "sans-serif", size: 16, language: "zh-Hans")).primary
        let cn = book.cascade(for: FontRequest(family: "sans-serif", size: 16, language: "zh-CN")).primary
        #expect(hans === cn)

        let sample = "直骨海"
        let sansFamilies = try ["ja", "zh-Hans", "zh-Hant", "ko"].map { lang in
            try fallbackFamily(
                sample,
                font: book.cascade(for: FontRequest(family: "sans-serif", size: 16, language: lang)).primary
            )
        }
        #expect(Set(sansFamilies).count == 4, "sans-serif CJK fallbacks: \(sansFamilies)")

        let serifFamilies = try ["ja", "zh-Hans", "zh-Hant", "ko"].map { lang in
            try fallbackFamily(
                sample,
                font: book.cascade(for: FontRequest(family: "serif", size: 16, language: lang)).primary
            )
        }
        #expect(Set(serifFamilies).count == 4, "serif CJK fallbacks: \(serifFamilies)")

        let uiFamilies = try ["ja", "zh-Hans", "zh-Hant", "ko"].map { lang in
            try fallbackFamily(
                sample,
                font: book.cascade(for: FontRequest(family: "system-ui", size: 16, language: lang)).primary
            )
        }
        #expect(Set(uiFamilies).count == 4, "system-ui CJK fallbacks: \(uiFamilies)")

        // End-to-end layout passes element lang into font cascade resolution.
        let document = HTMLParser.parse(
            """
            <p lang="ja">\(sample)</p>
            <p lang="zh-Hans">\(sample)</p>
            <p lang="zh-Hant">\(sample)</p>
            <p lang="ko">\(sample)</p>
            """
        )
        let rendered = LayoutEngine.render(
            document,
            css: "body, p { margin: 0; font: 16px sans-serif }",
            viewport: CGSize(width: 200, height: 200)
        )
        let renderedFamilies = try rendered.displayList.commands.compactMap { command -> String? in
            guard case .text(let text, let font, _, _, _) = command else { return nil }
            return try fallbackFamily(text, font: font)
        }
        #expect(renderedFamilies == sansFamilies)
    }

    @Test func fontSizeAdjustScalesMetricsKeysCachesAndValidatesValues() throws {
        // Validation & canonical normalization (CSS Fonts 5 §5.5).
        #expect(StyleSheet.propertyValue("none", for: "font-size-adjust") == "none")
        #expect(StyleSheet.propertyValue("0.5", for: "font-size-adjust") == "0.5")
        #expect(StyleSheet.propertyValue("ex-height 0.5", for: "font-size-adjust") == "0.5")
        #expect(StyleSheet.propertyValue("CAP-HEIGHT 0.7", for: "font-size-adjust") == "cap-height 0.7")
        #expect(
            StyleSheet.propertyValue("ch-width from-font", for: "font-size-adjust") == "ch-width from-font"
        )
        #expect(StyleSheet.propertyValue("ic-width 1", for: "font-size-adjust") == "ic-width 1")
        #expect(StyleSheet.propertyValue("ic-height 1", for: "font-size-adjust") == "ic-height 1")
        #expect(StyleSheet.propertyValue("from-font", for: "font-size-adjust") == "from-font")
        #expect(StyleSheet.propertyValue("0", for: "font-size-adjust") == "0")
        #expect(StyleSheet.propertyValue("-0.5", for: "font-size-adjust") == nil)
        #expect(StyleSheet.propertyValue("cap-height -1", for: "font-size-adjust") == nil)
        #expect(StyleSheet.propertyValue("bogus 0.5", for: "font-size-adjust") == nil)
        #expect(StyleSheet.propertyValue("0.5 0.6", for: "font-size-adjust") == nil)
        #expect(StyleSheet.propertyValue("cap-height", for: "font-size-adjust") == nil)

        // Inheritance.
        let sheet = StyleSheet(".parent { font-size-adjust: cap-height 0.7; }", viewportWidth: 200)
        let parent = sheet.style(for: Node(tag: "div", attributes: ["class": "parent"]))
        let child = sheet.style(for: Node(tag: "span"), inheriting: parent)
        #expect(child["font-size-adjust"] == "cap-height 0.7")

        let book = FontBook(fonts: [:])
        let requested = 20.0
        let base = book.cascade(for: FontRequest(family: "sans-serif", size: requested)).primary
        let baseSize = Double(CTFontGetSize(base))
        #expect(abs(baseSize - requested) < 0.01)

        // `none` leaves the font unscaled.
        var noneDetails = FontDetails()
        noneDetails.sizeAdjust = CSSFontSizeAdjust.parse("none")
        let noneFont = book.cascade(
            for: FontRequest(family: "sans-serif", size: requested, details: noneDetails)
        ).primary
        #expect(noneFont === base)

        // Numeric ex-height (default), cap-height, and ch-width scale metric to requested * targetAspect.
        for (spec, metric, target): (String, CSSFontSizeAdjust.Metric, Double) in [
            ("0.5", .exHeight, 0.5),
            ("cap-height 0.7", .capHeight, 0.7),
            ("ch-width 0.5", .chWidth, 0.5),
        ] {
            var details = FontDetails()
            details.sizeAdjust = try #require(CSSFontSizeAdjust.parse(spec))
            let adjusted = book.cascade(
                for: FontRequest(family: "sans-serif", size: requested, details: details)
            ).primary
            let baseAspect = try #require(StyledFont.aspectRatio(of: base, metric: metric))
            let expectedSize = requested * (target / baseAspect)
            #expect(abs(Double(CTFontGetSize(adjusted)) - expectedSize) < 0.05, "\(spec)")
        }

        // `from-font` keeps the primary font at its own requested size.
        var fromFontDetails = FontDetails()
        fromFontDetails.sizeAdjust = try #require(CSSFontSizeAdjust.parse("from-font"))
        let fromFont = book.cascade(
            for: FontRequest(family: "sans-serif", size: requested, details: fromFontDetails)
        ).primary
        #expect(abs(Double(CTFontGetSize(fromFont)) - requested) < 0.05)

        // `from-font` scales a secondary fallback face to match the first loaded face's metric.
        let primaryFont = book.cascade(for: FontRequest(family: "serif", size: requested)).primary
        let fallbackFont = book.cascade(for: FontRequest(family: "monospace", size: requested)).primary
        let primaryEx = try #require(StyledFont.aspectRatio(of: primaryFont, metric: .exHeight))
        let fallbackEx = try #require(StyledFont.aspectRatio(of: fallbackFont, metric: .exHeight))
        let scaledFallback = StyledFont(fallbackFont, details: nil, synthesis: FontSynthesis()).adjusted(
            requestedSize: requested,
            targetAspect: primaryEx,
            metric: .exHeight
        ).font
        #expect(abs(Double(CTFontGetSize(scaledFallback)) - requested * (primaryEx / fallbackEx)) < 0.05)

        // End-to-end FontCascade with `from-font` on mixed primary + fallback faces.
        let primaryStyled = StyledFont(primaryFont, details: nil, synthesis: FontSynthesis())
        let fallbackStyled = StyledFont(fallbackFont, details: nil, synthesis: FontSynthesis())
        let mixedCascade = FontCascade(
            faces: [
                .init(source: .loaded(primaryStyled, CharacterSet(charactersIn: "A")), ranges: nil),
                .init(source: .loaded(fallbackStyled, CharacterSet(charactersIn: "B")), ranges: nil),
            ],
            fallback: fallbackStyled,
            requestedSize: requested,
            sizeAdjust: fromFontDetails.sizeAdjust
        )
        var resolvedSizes: [String: Double] = [:]
        mixedCascade.forEachRun(in: "AB") { text, font in
            resolvedSizes[text] = Double(CTFontGetSize(font))
        }
        #expect(abs((resolvedSizes["A"] ?? 0) - requested) < 0.05)
        #expect(abs((resolvedSizes["B"] ?? 0) - requested * (primaryEx / fallbackEx)) < 0.05)

        // Zero requested size leaves font unscaled (no NaN / division by zero).
        let unscaled = StyledFont(base, details: nil, synthesis: FontSynthesis()).adjusted(
            requestedSize: 0,
            targetAspect: 0.5,
            metric: .exHeight
        ).font
        #expect(unscaled === base)
    }
}
