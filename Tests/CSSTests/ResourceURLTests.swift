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
}
