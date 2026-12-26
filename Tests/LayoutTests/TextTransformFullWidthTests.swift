import CSS
import CoreGraphics
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("CSS Text 3 text-transform full-width and full-size-kana")
struct TextTransformFullWidthTests {
    private func transformed(_ content: String, _ transform: String) -> String {
        let layout = LayoutEngine(
            HTMLParser.parse("<!doctype html><section>\(content)</section>"),
            css: "section { text-transform: \(transform); }",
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

    @Test func parsesAndCanonicallySerializesCombinations() {
        #expect(StyleSheet.propertyValue("none", for: "text-transform") == "none")
        #expect(StyleSheet.propertyValue("full-width", for: "text-transform") == "full-width")
        #expect(StyleSheet.propertyValue("full-size-kana", for: "text-transform") == "full-size-kana")
        #expect(
            StyleSheet.propertyValue("full-width uppercase", for: "text-transform") == "uppercase full-width"
        )
        #expect(
            StyleSheet.propertyValue("full-size-kana full-width capitalize", for: "text-transform")
                == "capitalize full-width full-size-kana"
        )
        #expect(
            StyleSheet.propertyValue("full-size-kana full-width", for: "text-transform")
                == "full-width full-size-kana"
        )
        #expect(
            StyleSheet.propertyValue("LOWERCASE FULL-SIZE-KANA", for: "text-transform")
                == "lowercase full-size-kana"
        )

        // Reject invalid combinations and duplicates
        #expect(!StyleSheet.supports("text-transform: none full-width"))
        #expect(!StyleSheet.supports("text-transform: uppercase lowercase"))
        #expect(!StyleSheet.supports("text-transform: capitalize uppercase"))
        #expect(!StyleSheet.supports("text-transform: full-width full-width"))
        #expect(!StyleSheet.supports("text-transform: full-size-kana full-size-kana"))
        #expect(!StyleSheet.supports("text-transform: full-width unknown"))
    }

    @Test func transformsASCIIAndSymbolsToFullWidth() {
        #expect(transformed("Abc 123!", "full-width") == "Ａｂｃ\u{3000}１２３！")
        #expect(transformed("¢£¥₩¬¦¯", "full-width") == "￠￡￥￦￢￤￣")
        #expect(transformed("⦅hi⦆", "full-width") == "｟ｈｉ｠")
        #expect(transformed("←→", "full-width") == "←→")
        #expect(transformed("\u{FFE9}\u{FFEB}", "full-width") == "←→")
    }

    @Test func transformsHalfwidthKatakanaWithDakutenAndHandakuten() {
        // Basic halfwidth katakana + punctuation
        #expect(transformed("｡｢ｶﾀｶﾅ｣､･ｰ", "full-width") == "。「カタカナ」、・ー")
        // Voiced (dakuten) and semi-voiced (handakuten) composition
        #expect(transformed("ｶﾞｷﾞｸﾞｹﾞｺﾞ ｻﾞｼﾞｽﾞｾﾞｿﾞ ﾀﾞﾁﾞﾂﾞﾃﾞﾄﾞ", "full-width") == "ガギグゲゴ\u{3000}ザジズゼゾ\u{3000}ダヂヅデド")
        #expect(transformed("ﾊﾞﾋﾞﾌﾞﾍﾞﾎﾞ ﾊﾟﾋﾟﾌﾟﾍﾟﾎﾟ ｳﾞﾜﾞｦﾞ", "full-width") == "バビブベボ\u{3000}パピプペポ\u{3000}ヴヷヺ")
        // Non-composable base followed by dakuten does not drop the mark
        #expect(transformed("ｱﾞ", "full-width") == "ア\u{3099}")
    }

    @Test func transformsSmallKanaToFullSizeKana() {
        // Hiragana
        #expect(transformed("ぁぃぅぇぉっゃゅょゎゕゖ", "full-size-kana") == "あいうえおつやゆよわかけ")
        // Katakana
        #expect(transformed("ァィゥェォッャュョヮヵヶ", "full-size-kana") == "アイウエオツヤユヨワカケ")
        // Katakana Phonetic Extensions
        #expect(transformed("ㇰㇱㇲㇳㇴㇵㇶㇷㇸㇹㇺㇻㇼㇽㇾㇿ", "full-size-kana") == "クシストヌハヒフヘホムラリルレロ")
        // Small Kana Extension
        #expect(transformed("\u{1B132}\u{1B150}\u{1B151}\u{1B152}", "full-size-kana") == "こゐゑを")
        #expect(transformed("\u{1B155}\u{1B164}\u{1B165}\u{1B166}\u{1B167}", "full-size-kana") == "コヰヱヲン")
        // Halfwidth small katakana without full-width stays halfwidth
        #expect(transformed("ｧｨｩｪｫｯｬｭｮ", "full-size-kana") == "ｱｲｳｴｵﾂﾔﾕﾖ")
    }

    @Test func combinesCaseFullWidthAndFullSizeKanaAcrossInlineBoundaries() {
        // capitalize + full-width must trigger markWordStarts across inline element boundaries!
        #expect(transformed("w<b>or</b>d two", "capitalize full-width") == "Ｗｏｒｄ\u{3000}Ｔｗｏ")
        #expect(transformed("hello ぁｧ", "uppercase full-width full-size-kana") == "ＨＥＬＬＯ\u{3000}あア")
        #expect(transformed("HELLO ッ", "full-size-kana full-width lowercase") == "ｈｅｌｌｏ\u{3000}ツ")
    }
}
