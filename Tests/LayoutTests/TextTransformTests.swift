import CSS
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("Text transform")
struct TextTransformTests {
    @Test(arguments: [
        ("one <b>two</b> three", "One Two Three"),
        // A tag does not end a word, but a block, a break, a float and an image do.
        ("w<b>or</b>d <i>x</i>yz", "Word Xyz"),
        ("x<p>para</p>tail", "XParaTail"),
        ("one<br>two", "OneTwo"),
        ("one<svg></svg>two<wbr>three", "OneTwothree"),
        ("on<i style='float:left'>two</i>e", "OnTwoe"),
        ("on<i style='position:absolute'>two</i>e", "OnTwoe"),
        ("fo<i style='text-transform:none'>ur </i>five", "Four Five"),
        // The items of a container are blocks.
        ("<p style='display:flex'><i>one</i><b>two</b><i style='float:left'>on</i>e</p>", "OneTwoOnE"),
        ("<p style='display:grid'><u style='display:contents'><i>one</i></u><b>two</b></p>", "OneTwo"),
        ("<p style='display:-webkit-box'><i>one</i><b>two</b></p>", "Onetwo"),
        // Punctuation separates words, except for an apostrophe between letters.
        ("one-two one/two (three) \"four\" 'five'", "One-Two One/Two (Three) \"Four\" 'Five'"),
        ("“one” ‘two’ don't l’été one_two", "“One” ‘Two’ Don't L’été One_two"),
        ("'<b>one</b>' a-<b>bc</b>", "'One' A-Bc"),
        ("3rd a1b tWO", "3rd A1b TWO"),
        ("one&shy;two one&nbsp;two one&#x200B;two", "One\u{AD}two One\u{A0}Two One\u{200B}Two"),
        ("日abc ǆ ﬁx e&#x301;a", "日Abc ǅ Fix E\u{301}a"),
        ("<p lang=nl>ijs bijl i<b>jl</b> íj&#x301;</p>", "IJs Bijl Ijl ÍJ\u{301}"),
        ("<p lang=tr>istanbul</p>", "İstanbul"),
    ])
    func capitalizationStartsAtWords(content: String, expected: String) {
        #expect(text(content, "text-transform:capitalize") == expected)
    }

    @Test(arguments: [
        ("uppercase", "de", "straße", "STRASSE"), ("uppercase", "tr-TR", "ilık", "İLIK"),
        ("uppercase", "", "ilık", "ILIK"), ("lowercase", "az", "İI", "iı"),
        ("lowercase", "", "ΟΔΟΣ ΣΑΣ. Σ", "οδος σας. σ"), ("lowercase", "el", "ΟΔΟΣ", "οδος"),
        ("uppercase", "el", "άλφα ή μαΐου ρωμέικα", "ΑΛΦΑ Ή ΜΑΪΟΥ ΡΩΜΕΪΚΑ"),
        ("uppercase", "", "άλφα", "ΆΛΦΑ"), ("lowercase", "lt", "Ì", "i\u{307}\u{300}"),
    ])
    func caseFollowsTheLanguage(transform: String, language: String, source: String, expected: String) {
        let content = "<p lang='\(language)'>\(source)</p>"
        #expect(text(content, "text-transform:\(transform)") == expected)
    }

    @Test func preservedSpacesStay() {
        #expect(text("  a  b ", "text-transform:capitalize; white-space:pre") == "  A  B ")
    }

    private func text(_ content: String, _ style: String) -> String {
        let layout = LayoutEngine(
            HTMLParser.parse("<!doctype html><section>\(content)</section>"),
            css: "section { \(style) }",
            viewport: CGSize(width: 800, height: 200),
            images: [:],
            fonts: [:]
        )
        var result = ""
        func visit(_ box: Box) {
            if box.node.tag == "#text" {
                result += box.textTransform.apply(to: box.node.data, continuesWord: box.continuesWord)
            }
            for child in box.children { visit(child) }
        }
        visit(layout.root)
        return result
    }
}
