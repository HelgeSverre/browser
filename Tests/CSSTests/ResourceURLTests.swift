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
}
