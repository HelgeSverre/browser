import DOM
import Testing

@testable import CSS

@Suite("CSS URL values")
struct ResourceURLTests {
    @Test("quoted and unquoted URL input has one CSSOM serialization")
    func serializesURLValues() {
        #expect(cssSerializedURL(#"url("map.svg")"#) == #"url("map.svg")"#)
        #expect(cssSerializedURL(#"url( "map.svg" )"#) == #"url("map.svg")"#)
        #expect(cssSerializedURL("url(icon\\20 file.svg)") == #"url("icon file.svg")"#)
        #expect(cssSerializedURL("url(icon.svg") == #"url("icon.svg")"#)
        #expect(cssSerializedURL("url(\"a\\\nb.svg\")") == #"url("ab.svg")"#)
        #expect(cssSerializedURL("url(") == #"url("")"#)
    }

    @Test("resource discovery excludes inert text and same-document fragments")
    func discoversExternalURLsOnly() {
        let source =
            #"content: "url(ignored.svg)"; a { background:url(icon.svg#mark) } b { mask:url(#clip) }"#
        #expect(cssResourceURLs(in: source).map(\.value) == ["icon.svg#mark"])
    }

    @Test("invalid URL functions do not replace a previous specified value")
    func rejectsMalformedURLValues() {
        #expect(CSSPropertyValue.normalized(#"url("unterminated)"#, for: "background-image") == nil)
        #expect(CSSPropertyValue.normalized("url(file name.svg)", for: "background-image") == nil)
        #expect(CSSPropertyValue.normalized("url(a b,c)", for: "background-image") == nil)
        #expect(CSSPropertyValue.normalized("url(a),", for: "background-image") == nil)
        #expect(
            CSSPropertyValue.normalized(
                "url(icon.svg), linear-gradient(red, blue)",
                for: "background-image"
            ) == #"url("icon.svg"), linear-gradient(red, blue)"#
        )
        #expect(CSSPropertyValue.normalized(#"linear-gradient(red, blue)"#, for: "background-image") != nil)
    }

    @Test("resource URL scanning handles casing, comments, strings, boundaries, imports, and UTF-8 ranges")
    func resourceURLScanningEdgeCases() {
        let source =
            "/* url(comment.png) image-set(\"comment-set.png\" 1x) */\n"
            + ".s { content: \"url(double.png) \\\" url(after-esc.png) \\0a\nurl(after-hex-nl.png) \\\nurl(after-cont.png)\"; }\n"
            + ".t { content: 'url(single.png)'; }\n"
            + "@import url(first.css);\n"
            + "@IMPORT   URL(\"second.css\");\n"
            + ".u { background: UrL(mixed.png); }\n"
            + ".bad { background: myurl(skip1.png); color: éurl(skip2.png); }\n"
            + ".emoji::before { content: \"🎨\"; }\n"
            + ".after-emoji { background: image-set(\"set1.png\" 1x); }\n"
            + ".wk { background: -WEBKIT-IMAGE-SET('set2.png' 2x); }"
        let imageURLs = cssImageResourceURLs(in: source)
        #expect(imageURLs.map(\.value) == ["first.css", "second.css", "mixed.png", "set1.png", "set2.png"])
        #expect(imageURLs.map(\.isImport) == [true, true, false, false, false])
        #expect(
            imageURLs.map { String(source[$0.range]) } == [
                "url(first.css)",
                #"URL("second.css")"#,
                "UrL(mixed.png)",
                #""set1.png""#,
                "'set2.png'",
            ]
        )

        let resourceURLs = cssResourceURLs(in: source)
        #expect(resourceURLs.map(\.value) == ["first.css", "second.css", "mixed.png"])
        #expect(resourceURLs.map(\.isImport) == [true, true, false])

        // Fast-reject input without url( or image-set(.
        let noURLs = ".box { color: red; background: linear-gradient(blue, green); width: 100%; }"
        #expect(cssImageResourceURLs(in: noURLs).isEmpty)
        #expect(cssResourceURLs(in: noURLs).isEmpty)

        // Unterminated comment stops scanning cleanly.
        #expect(
            cssImageResourceURLs(in: "a { background: url(ok.png); } /* url(hidden.png)").map(\.value) == [
                "ok.png"
            ]
        )
    }

    @Test("image-set discovers bare string and url() candidates, filters types, and selects by resolution")
    func imageSetDiscoveryParsingAndSelection() throws {
        let source = """
            .c { content: "ignored.png"; }
            .a { background-image: image-set("one.png" 1x, url(two.png) 2x type("image/png"), "skip.jxl" 2x type("image/jxl")); }
            .b { background-image: -webkit-image-set('low.png' 96dpi, 'high.png' 192dpi); }
            """
        #expect(
            cssImageResourceURLs(in: source).map(\.value) == [
                "one.png", "two.png", "skip.jxl", "low.png", "high.png",
            ]
        )
        let node = Node(tag: "div", attributes: ["class": "a"])
        let sheet = StyleSheet(source, viewportWidth: 320)
        #expect(sheet.referencedImages(in: [node]) == Set(["one.png", "two.png", "skip.jxl"]))

        let parsed = try #require(
            CSSImageSet.parse(
                #"image-set("a.png" 1x, "jxl.png" type("image/jxl") 2x, url(b.png) 192dpi type("image/png"))"#
            )
        )
        #expect(CSSImageSet.select(from: parsed, scale: 1)?.source == .url("a.png"))
        #expect(CSSImageSet.select(from: parsed, scale: 2)?.source == .url("b.png"))
        #expect(CSSImageSet.select(from: parsed, scale: 3)?.source == .url("b.png"))

        let dpcm = try #require(CSSImageSet.parse(#"image-set("a.png" 37.8dpcm, "b.png" 75.6dpcm)"#))
        #expect(CSSImageSet.select(from: dpcm, scale: 1.5)?.source == .url("b.png"))

        let grads = try #require(
            CSSImageSet.parse(
                "image-set(linear-gradient(red, blue) 1x, linear-gradient(green, yellow) 2x)"
            )
        )
        #expect(CSSImageSet.select(from: grads, scale: 1)?.source == .gradient("linear-gradient(red, blue)"))
        #expect(
            CSSImageSet.select(from: grads, scale: 2)?.source == .gradient("linear-gradient(green, yellow)")
        )

        for invalid in [
            "image-set()",
            #"image-set("a.png" 1x, )"#,
            #"image-set("a.png" 0x)"#,
            #"image-set("a.png" -1x)"#,
            #"image-set("a.png" 1x 2x)"#,
            #"image-set("a.png" type("image/png") type("image/jpeg"))"#,
            #"image-set(image-set("a.png" 1x) 1x)"#,
        ] {
            #expect(CSSImageSet.parse(invalid) == nil)
        }
    }

    @Test("image-set scanning handles mixed case, identifier boundaries, truncated input, and large sheets")
    func imageSetScanningBoundariesAndScale() {
        let source = """
            .upper { background-image: IMAGE-SET("upper.png" 1x, URL(upper2.png) 2x); }
            .prefixed { background-image: -WebKit-Image-Set('pref.png' 1x); }
            .boundary1 { background-image: my-image-set("skip1.png" 1x); }
            .boundary2 { background-image: my-webkit-image-set("skip2.png" 1x); }
            .boundary3 { background-image: _image-set("skip3.png" 1x); }
            .boundary4 { background-image: 1image-set("skip4.png" 1x); }
            .boundary5 { background-image: éimage-set("skip5.png" 1x); }
            """
        #expect(cssImageResourceURLs(in: source).map(\.value) == ["upper.png", "upper2.png", "pref.png"])

        for truncated in [
            "",
            "-",
            "i",
            "image-se",
            "image-set",
            "-webkit-image-se",
            "-webkit-image-set",
            "image-set(",
            "-webkit-image-set(",
        ] {
            #expect(cssImageResourceURLs(in: truncated).isEmpty, "Unexpected match for \(truncated)")
        }

        // Large synthetic stylesheet (~200 KB) should scan in linear time rather than quadratic.
        let rule = ".item-box { display: block; margin: 0 8px; padding: 4px 12px; color: #333; }\n"
        let repeated = String(repeating: rule, count: 2_600)
        let large = repeated + #".hero { background-image: Image-Set("hero.png" 1x); }"#
        #expect(large.utf8.count > 200_000)
        let clock = ContinuousClock()
        let start = clock.now
        let found = cssImageResourceURLs(in: large)
        let elapsed = clock.now - start
        #expect(found.map(\.value) == ["hero.png"])
        #expect(elapsed < .seconds(5), "Expected linear scan on 200 KB CSS, took \(elapsed)")
    }

    @Test("image() and cross-fade() validate syntax strictly and normalize weights")
    func imageAndCrossFadeValidation() throws {
        // Valid image() forms.
        for valid in [
            "image(red)",
            "image(currentColor)",
            "image(ltr red)",
            #"image(url("a.png"), green)"#,
            #"image("a.png", rgb(0, 128, 0))"#,
            "image(url(a.png), url(b.png))",
        ] {
            #expect(
                CSSPropertyValue.normalized(valid, for: "background-image") != nil,
                "Expected valid: \(valid)"
            )
        }
        // Invalid image() forms.
        for invalid in [
            "image()",
            "image(ltr)",
            "image(red, )",
            "image(red, blue)",
            "image(notacolor)",
            "image(url(a b))",
            "image(red",
        ] {
            #expect(
                CSSPropertyValue.normalized(invalid, for: "background-image") == nil,
                "Expected invalid: \(invalid)"
            )
        }

        // Valid cross-fade() forms and weight normalization.
        let explicit = try #require(CSSCrossFade.parse("cross-fade(25% image(red), 75% image(blue))"))
        #expect(explicit.normalizedWeights() == [0.25, 0.75])

        let reversed = try #require(CSSCrossFade.parse("cross-fade(red 25%, blue)"))
        #expect(reversed.normalizedWeights() == [0.25, 0.75])

        let equal = try #require(CSSCrossFade.parse("cross-fade(image(red), image(blue))"))
        #expect(equal.normalizedWeights() == [0.5, 0.5])

        let overflow = try #require(CSSCrossFade.parse("cross-fade(80% red, 80% blue, green)"))
        #expect(overflow.normalizedWeights() == [0.5, 0.5, 0.0])

        #expect(
            CSSPropertyValue.normalized(
                "cross-fade(40% linear-gradient(red, yellow), 60% rgb(0, 0, 255))",
                for: "background-image"
            ) != nil
        )
        // Invalid cross-fade() forms.
        for invalid in [
            "cross-fade()",
            "cross-fade(red, )",
            "cross-fade(-10% red, blue)",
            "cross-fade(120% red, blue)",
            "cross-fade(25% 50% red)",
            "cross-fade(none, red)",
            "cross-fade(notacolor, red)",
            "cross-fade(red",
        ] {
            #expect(
                CSSPropertyValue.normalized(invalid, for: "background-image") == nil,
                "Expected invalid: \(invalid)"
            )
        }
    }

    @Test("referencedImages resolves var() URL chains and ignores non-URL custom properties")
    func referencedImagesHandlesCustomPropertyChainsAndIgnoresNonURLCustomProperties() {
        // Sheet with many non-URL custom properties using oklch/var/calc produces no false URLs.
        let nonURLSheet = StyleSheet(
            """
            * {
                --tone: oklch(0.6 0.2 250);
                --accent: var(--tone);
                --gap: calc(4px * 2);
                color: var(--accent);
            }
            .card { background-image: linear-gradient(var(--tone), var(--accent)); }
            .hero { background-image: url(hero.png); }
            """,
            viewportWidth: 800
        )
        let card = Node(tag: "div", attributes: ["class": "card"])
        let hero = Node(tag: "div", attributes: ["class": "hero"])
        #expect(nonURLSheet.referencedImages(in: [card]) == Set())
        #expect(nonURLSheet.referencedImages(in: [card, hero]) == Set(["hero.png"]))

        // Multi-hop var() -> var() -> url() / image-set(), inline custom props, fallback URLs, and cycles.
        let chainSheet = StyleSheet(
            """
            :root {
                --noise-a: oklch(0.5 0.1 120);
                --noise-b: var(--noise-a);
                --step2: url(chained.png);
                --step1: var(--step2);
                --set-var: image-set("set-a.png" 1x, url(set-b.png) 2x);
                --cycle-a: var(--cycle-b);
                --cycle-b: var(--cycle-a);
                --unused: url(unreferenced.png);
            }
            .chained { background-image: var(--step1); }
            .image-set-host { mask-image: var(--set-var); }
            .cyclic { background-image: var(--cycle-a); }
            .fallback { border-image-source: var(--missing, url(fallback.png)); }
            .inline-target { background-image: var(--inline-bg); }
            .unmatched { background-image: var(--unused); }
            """,
            viewportWidth: 800
        )
        let document = Node(tag: "#document")
        let root = Node(tag: "html")
        document.append(root)
        let chained = Node(tag: "div", attributes: ["class": "chained"])
        let setHost = Node(tag: "div", attributes: ["class": "image-set-host"])
        let cyclic = Node(tag: "div", attributes: ["class": "cyclic"])
        let fallback = Node(tag: "div", attributes: ["class": "fallback"])
        let inlineTarget = Node(
            tag: "div",
            attributes: ["class": "inline-target", "style": "--inline-bg: url(inline-custom.png)"]
        )
        let inlineDirect = Node(
            tag: "div",
            attributes: ["style": "background-image: var(--step2)"]
        )
        #expect(
            chainSheet.referencedImages(in: [
                root, chained, setHost, cyclic, fallback, inlineTarget, inlineDirect,
            ])
                == Set(["chained.png", "set-a.png", "set-b.png", "fallback.png", "inline-custom.png"])
        )
    }
}
