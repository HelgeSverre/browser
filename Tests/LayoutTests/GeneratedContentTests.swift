import CSS
import CoreText
import DOM
import Foundation
import Graphics
import HTML
import Layout
import Testing

@Suite("Generated content")
struct GeneratedContentTests {
    @Test(arguments: ["flex", "grid"])
    func contentsPromotesGeneratedAndNestedItems(display: String) throws {
        let document = HTMLParser.parse("<main><div><span><a href='/next'>Go</a></span></div></main>")
        let link = try #require(document.descendants.first { $0.tag == "a" })
        let engine = LayoutEngine(
            document,
            css: """
                body { margin:0 }
                main { display:\(display); grid-template-columns:1fr 1fr; width:100% }
                div, span { display:contents; font-size:10vw }
                div::before { content:""; display:block }
                div::before, a { flex:1; height:1em }
                """,
            viewport: CGSize(width: 100, height: 80),
            images: [:],
            fonts: [:]
        )
        for width: CGFloat in [100, 160] {
            engine.resize(to: CGSize(width: width, height: 80))
            let result = engine.paint(scroll: 0)
            let expected = CGRect(x: width / 2, y: 0, width: width / 2, height: width / 10)
            #expect(result.frames[ObjectIdentifier(link)] == expected)
            #expect(result.links.first?.href == "/next")
        }
    }

    @Test func universalGeneratedContentIsLimitedToElements() throws {
        let document = HTMLParser.parse("<body><main>sample</main></body>")
        let result = LayoutEngine.render(
            document,
            css: "*::before { content:'+'; display:block; height:5px } body { margin:0 }",
            viewport: CGSize(width: 120, height: 90)
        )
        let root = try #require(document.children.first { $0.tag == "html" })
        #expect(result.frames[ObjectIdentifier(root)]?.minY == 0)
        let markers = result.displayList.commands.filter {
            if case .text("+", _, _, _, _) = $0 { return true }
            return false
        }
        #expect(
            markers.count == document.descendants.filter { ["html", "body", "main"].contains($0.tag) }.count
        )
    }

    @Test func pseudoElementsCascadeInOrderAndUseOriginAttributes() throws {
        let document = HTMLParser.parse("<main><a href='/next' data-label='tip'>body</a></main>")
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:0; font:16px Times }
                a { color:#010203 }
                a::before { content:'[' ATTR(DATA-label) ']'; color:red }
                a:after { content:'!'; color:blue }
                """,
            viewport: CGSize(width: 180, height: 80)
        )
        let text = result.displayList.commands.compactMap { command -> (String, Color)? in
            if case .text(let value, _, let color, _, _) = command { return (value, color) }
            return nil
        }
        #expect(text.map(\.0) == ["[tip]", "body", "!"])
        #expect(
            text.map(\.1) == [
                Color(1, 0, 0, 1), Color(Float(1) / 255, Float(2) / 255, Float(3) / 255, 1),
                Color(0, 0, 1, 1),
            ]
        )
        let link = try #require(result.links.first)
        #expect(link.href == "/next")
        let plain = LayoutEngine.render(
            document,
            css: "body { margin:0; font:16px Times } a { color:#010203 }",
            viewport: CGSize(width: 180, height: 80)
        )
        let generatedBounds = result.links.map(\.rect).reduce(CGRect.null) { $0.union($1) }
        let plainBounds = plain.links.map(\.rect).reduce(CGRect.null) { $0.union($1) }
        #expect(generatedBounds.width > plainBounds.width)
    }

    @Test func relativeFontSizesOfPseudoElementsResolveOnce() throws {
        let result = LayoutEngine.render(
            HTMLParser.parse("<p>a</p>"),
            css: "p { font:16px Times } p::before { content:'b'; font-size:2em }",
            viewport: CGSize(width: 180, height: 80)
        )
        let sizes = result.displayList.commands.compactMap { command -> [String: CGFloat]? in
            guard case .text(let text, let font, _, _, _) = command else { return nil }
            return [text: CTFontGetSize(font)]
        }
        #expect(sizes == [["b": 32], ["a": 16]])
    }

    @Test func emptyBlockPseudoBoxesParticipateInFlowAndResizeWithoutDomNodes() throws {
        let document = HTMLParser.parse("<main><p>text</p></main>")
        let paragraph = try #require(document.descendants.first { $0.tag == "p" })
        let style = """
            body { margin:0; font:16px Times }
            p::before { content:''; display:block; height:7px; border:2px solid red }
            p::after { content:none; display:block; height:99px }
            @media (min-width:100px) { p::before { height:13px } }
            """
        let engine = LayoutEngine(
            document,
            css: style,
            viewport: CGSize(width: 80, height: 80),
            images: [:],
            fonts: [:]
        )
        let compact = engine.paint(scroll: 0)
        engine.resize(to: CGSize(width: 160, height: 80))
        let wide = engine.paint(scroll: 0)
        let paragraphFrame = try #require(compact.frames[ObjectIdentifier(paragraph)])
        #expect(paragraphFrame.height >= 11)
        #expect(
            compact.displayList.commands.contains {
                if case .stroke(_, let color, let width, _) = $0 {
                    return color == Color(1, 0, 0, 1) && width == 2
                }
                return false
            }
        )
        #expect(document.descendants.filter { $0.tag == "#generated" }.isEmpty)
        #expect(try #require(wide.frames[ObjectIdentifier(paragraph)]?.height) == paragraphFrame.height + 6)
    }

    @Test func quotesPropertyAndQuoteKeywordsTrackNestingDepth() throws {
        for valid in ["auto", "none", #""[" "]""#, #""«" "»" "‹" "›""#, #"'"' '"'"#] {
            #expect(StyleSheet.supports("quotes: \(valid)"))
        }
        for invalid in [#""only-one""#, #""a" "b" "c""#, "", "123", "bogus"] {
            #expect(!StyleSheet.supports("quotes: \(invalid)"))
        }
        let sheet = StyleSheet(#"p { quotes: "[" "]"; quotes: "odd"; }"#, viewportWidth: 400)
        #expect(sheet.style(for: Node(tag: "p"))["quotes"] == #""[" "]""#)

        func renderedTexts(_ html: String, css: String = "") -> [String] {
            LayoutEngine.render(
                HTMLParser.parse(html),
                css: "body { margin:0; font:16px Times } " + css,
                viewport: CGSize(width: 300, height: 100)
            ).displayList.commands.compactMap { command in
                if case .text(let value, _, _, _, _) = command { return value }
                return nil
            }
        }

        // Default <q> quotes alternate typographic marks.
        #expect(renderedTexts("<p><q>a<q>b</q>c</q></p>").joined() == "\u{201C}a\u{2018}b\u{2019}c\u{201D}")

        // Custom quote pairs clamp to the last pair when nested deeper.
        #expect(
            renderedTexts(
                "<p><q>a<q>b<q>c</q></q></q></p>",
                css: #"p { quotes: "[" "]" "<" ">" }"#
            ).joined() == "[a<b<c>>]"
        )

        // no-open-quote / no-close-quote advance depth without emitting marks.
        #expect(
            renderedTexts(
                "<p><i>x</i></p>",
                css: """
                    p { quotes: "[" "]" "<" ">" }
                    p::before { content: no-open-quote }
                    i::before { content: open-quote }
                    i::after { content: close-quote }
                    p::after { content: no-close-quote }
                    """
            ).joined() == "<x>"
        )

        // quotes: none suppresses marks while still advancing quote depth for descendants.
        #expect(
            renderedTexts(
                "<p><q class='outer'><q class='inner'>mid</q></q></p>",
                css: """
                    .outer { quotes: none }
                    .inner { quotes: "{" "}" "(" ")" }
                    """
            ).joined() == "(mid)"
        )
    }

    @Test func alternativeTextIsPreservedInSerializationAndIgnoredVisually() throws {
        #expect(StyleSheet.supports(#"content: "x" / "alt""#))
        #expect(
            GeneratedContent.serialized(#""x" / "alt""#) { _ in nil } == #""x" / "alt""#
        )
        #expect(
            GeneratedContent.serialized(#""a" counter(c) / "item" attr(data-alt)"#) {
                $0 == "data-alt" ? "two" : nil
            } == #""a" counter(c) / "item" "two""#
        )
        #expect(GeneratedContent.serialized(#""x" / """#) { _ in nil } == #""x" / """#)
        #expect(GeneratedContent.serialized(#"/ "alt""#) { _ in nil } == nil)
        #expect(GeneratedContent.serialized(#""x" /"#) { _ in nil } == nil)
        #expect(GeneratedContent.serialized(#""x" / "a" / "b""#) { _ in nil } == nil)
        #expect(GeneratedContent.serialized(#""x" / bogus"#) { _ in nil } == nil)

        let document = HTMLParser.parse("<p>body</p>")
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:0; font:16px Times; counter-reset:step 2 }
                p::before { content:"(" counter(step) ") " / "step description" }
                p::after { content:"!" / "exclamation" }
                """,
            viewport: CGSize(width: 240, height: 80)
        )
        let texts = result.displayList.commands.compactMap { command -> String? in
            if case .text(let value, _, _, _, _) = command { return value }
            return nil
        }
        #expect(texts == ["(2)", "body", "!"])
    }

    @Test func attrSupportsWhitespaceFallbacksAndTypes() throws {
        let attributes = ["data-label": "ok", "data-empty": "", "data-size": "12", "data-bad": "abc"]
        let lookup: (String) -> String? = { attributes[$0] }

        #expect(GeneratedContent.serialized(#"attr( data-label )"#, attribute: lookup) == #""ok""#)
        #expect(
            GeneratedContent.serialized(#"attr(data-label, "fallback")"#, attribute: lookup) == #""ok""#
        )
        #expect(
            GeneratedContent.serialized(#"attr(data-empty, "fallback")"#, attribute: lookup) == #""""#
        )
        #expect(
            GeneratedContent.serialized(#"attr(data-missing, "a, b (c)")"#, attribute: lookup)
                == #""a, b (c)""#
        )
        #expect(
            GeneratedContent.serialized(#"attr(data-missing, attr(data-label, "inner"))"#, attribute: lookup)
                == #""ok""#
        )
        #expect(
            GeneratedContent.serialized(#"attr(data-size px, "0px")"#, attribute: lookup) == #""12px""#
        )
        #expect(
            GeneratedContent.serialized(#"attr(data-size %, "0%")"#, attribute: lookup) == #""12%""#
        )
        #expect(
            GeneratedContent.serialized(#"attr(data-bad px, "fallback")"#, attribute: lookup)
                == #""fallback""#
        )
        #expect(
            GeneratedContent.serialized(#"attr(data-size type(<integer>), "0")"#, attribute: lookup)
                == #""12""#
        )
        #expect(
            GeneratedContent.serialized(#"attr(data-bad type(<number>), "0")"#, attribute: lookup)
                == #""0""#
        )
        #expect(
            GeneratedContent.serialized(#"attr(data-label raw-string, "fallback")"#, attribute: lookup)
                == #""ok""#
        )
        #expect(GeneratedContent.serialized(#"attr(data-missing, )"#, attribute: lookup) == nil)
        #expect(GeneratedContent.serialized(#"attr(data-missing, bogus)"#, attribute: lookup) == nil)
        #expect(GeneratedContent.serialized(#"attr(data-size bogusunit)"#, attribute: lookup) == nil)
        #expect(GeneratedContent.serialized(#"attr(data-size type(<bogus>))"#, attribute: lookup) == nil)

        let document = HTMLParser.parse(#"<p data-empty=""></p>"#)
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:0; font:16px Times }
                p::before { content:attr(data-missing, "fb") }
                p::after { content:attr(data-empty, "unused") }
                """,
            viewport: CGSize(width: 180, height: 80)
        )
        let texts = result.displayList.commands.compactMap { command -> String? in
            if case .text(let value, _, _, _, _) = command { return value }
            return nil
        }
        #expect(texts == ["fb"])
    }
}
