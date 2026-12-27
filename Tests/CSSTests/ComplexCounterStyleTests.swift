import CSS
import Testing

@Suite("CSS Counter Styles 3 §7 complex predefined counter styles")
struct ComplexCounterStyleTests {
    @Test func formatsJapaneseInformalAndFormal() {
        // japanese-informal: drops 1 before 十/百/千, drops internal zeros, zero = 〇, negative = マイナス
        let informalCases: [(Int, String)] = [
            (-9999, "マイナス九千九百九十九"),
            (-100, "マイナス百"),
            (-11, "マイナス十一"),
            (-1, "マイナス一"),
            (0, "〇"),
            (1, "一"),
            (10, "十"),
            (11, "十一"),
            (19, "十九"),
            (20, "二十"),
            (100, "百"),
            (101, "百一"),
            (110, "百十"),
            (111, "百十一"),
            (1000, "千"),
            (1001, "千一"),
            (1010, "千十"),
            (1111, "千百十一"),
            (2025, "二千二十五"),
            (9999, "九千九百九十九"),
            // Out of range -> cjk-decimal fallback (note cjk-decimal range is 0..∞, so -10000 falls through to decimal)
            (10000, "一〇〇〇〇"),
            (-10000, "-10000"),
        ]
        for (value, expected) in informalCases {
            #expect(
                CounterStyle.text(for: value, in: "japanese-informal") == expected,
                "japanese-informal(\(value))"
            )
        }
        #expect(CounterStyle.affixes(for: "japanese-informal") == ("", "、"))
        #expect(CounterStyle.named("japanese-informal")?.speakAs == "numbers")

        // japanese-formal: never drops 1, formal digits 壱/弐/参/伍, markers 拾/百/阡, zero = 零
        let formalCases: [(Int, String)] = [
            (-100, "マイナス壱百"),
            (0, "零"),
            (1, "壱"),
            (2, "弐"),
            (3, "参"),
            (5, "伍"),
            (10, "壱拾"),
            (11, "壱拾壱"),
            (100, "壱百"),
            (105, "壱百伍"),
            (1000, "壱阡"),
            (1111, "壱阡壱百壱拾壱"),
            (9999, "九阡九百九拾九"),
            (10000, "一〇〇〇〇"),
        ]
        for (value, expected) in formalCases {
            #expect(
                CounterStyle.text(for: value, in: "japanese-formal") == expected,
                "japanese-formal(\(value))"
            )
        }
        #expect(CounterStyle.affixes(for: "japanese-formal") == ("", "、"))
    }

    @Test func formatsKoreanHangulAndHanjaStyles() {
        // korean-hangul-formal: never drops 1, negative = "마이너스 ", suffix = ", "
        let hangulCases: [(Int, String)] = [
            (-10, "마이너스 일십"),
            (-1, "마이너스 일"),
            (0, "영"),
            (1, "일"),
            (10, "일십"),
            (11, "일십일"),
            (100, "일백"),
            (101, "일백일"),
            (1000, "일천"),
            (1234, "일천이백삼십사"),
            (9999, "구천구백구십구"),
            (10000, "一〇〇〇〇"),
        ]
        for (value, expected) in hangulCases {
            #expect(
                CounterStyle.text(for: value, in: "korean-hangul-formal") == expected,
                "korean-hangul-formal(\(value))"
            )
        }
        #expect(CounterStyle.affixes(for: "korean-hangul-formal") == ("", ", "))

        // korean-hanja-informal: drops 1 before 十/百/千, zero = 零, negative = "마이너스 ", suffix = ", "
        let hanjaInformalCases: [(Int, String)] = [
            (-100, "마이너스 百"),
            (0, "零"),
            (10, "十"),
            (11, "十一"),
            (100, "百"),
            (101, "百一"),
            (1000, "千"),
            (1111, "千百十一"),
            (10000, "一〇〇〇〇"),
        ]
        for (value, expected) in hanjaInformalCases {
            #expect(
                CounterStyle.text(for: value, in: "korean-hanja-informal") == expected,
                "korean-hanja-informal(\(value))"
            )
        }
        #expect(CounterStyle.affixes(for: "korean-hanja-informal") == ("", ", "))

        // korean-hanja-formal: never drops 1, 壹/貳/參 + 拾/百/仟, negative = "마이너스 ", suffix = ", "
        let hanjaFormalCases: [(Int, String)] = [
            (-23, "마이너스 貳拾參"),
            (0, "零"),
            (1, "壹"),
            (10, "壹拾"),
            (100, "壹百"),
            (1000, "壹仟"),
            (1234, "壹仟貳百參拾四"),
            (9999, "九仟九百九拾九"),
            (10000, "一〇〇〇〇"),
        ]
        for (value, expected) in hanjaFormalCases {
            #expect(
                CounterStyle.text(for: value, in: "korean-hanja-formal") == expected,
                "korean-hanja-formal(\(value))"
            )
        }
        #expect(CounterStyle.affixes(for: "korean-hanja-formal") == ("", ", "))
    }

    @Test func formatsChineseInformalFormalAndCjkIdeographicAlias() {
        // simp-chinese-informal: drops 1 before 十 ONLY for 10..19, collapses internal zeros to 零, negative = 负
        let simpInformalCases: [(Int, String)] = [
            (-101, "负一百零一"),
            (-11, "负十一"),
            (0, "零"),
            (1, "一"),
            (10, "十"),
            (11, "十一"),
            (19, "十九"),
            (20, "二十"),
            (100, "一百"),
            (101, "一百零一"),
            (110, "一百一十"),
            (111, "一百一十一"),
            (1000, "一千"),
            (1001, "一千零一"),
            (1010, "一千零一十"),
            (1100, "一千一百"),
            (1205, "一千二百零五"),
            (9999, "九千九百九十九"),
            (10000, "一〇〇〇〇"),
        ]
        for (value, expected) in simpInformalCases {
            #expect(
                CounterStyle.text(for: value, in: "simp-chinese-informal") == expected,
                "simp-chinese-informal(\(value))"
            )
        }
        #expect(CounterStyle.affixes(for: "simp-chinese-informal") == ("", "、"))

        // trad-chinese-informal and alias cjk-ideographic: negative = 負
        #expect(CounterStyle.text(for: -101, in: "trad-chinese-informal") == "負一百零一")
        #expect(CounterStyle.text(for: -101, in: "cjk-ideographic") == "負一百零一")
        #expect(CounterStyle.text(for: 1001, in: "cjk-ideographic") == "一千零一")
        #expect(CounterStyle.text(for: 11, in: "cjk-ideographic") == "十一")
        #expect(CounterStyle.text(for: 110, in: "cjk-ideographic") == "一百一十")
        #expect(CounterStyle.affixes(for: "cjk-ideographic") == ("", "、"))

        // simp-chinese-formal: 零壹贰叁肆伍陆柒捌玖 + 拾佰仟, never drops 1, negative = 负
        let simpFormalCases: [(Int, String)] = [
            (-1001, "负壹仟零壹"),
            (0, "零"),
            (10, "壹拾"),
            (11, "壹拾壹"),
            (100, "壹佰"),
            (101, "壹佰零壹"),
            (1010, "壹仟零壹拾"),
            (2368, "贰仟叁佰陆拾捌"),
            (10000, "一〇〇〇〇"),
        ]
        for (value, expected) in simpFormalCases {
            #expect(
                CounterStyle.text(for: value, in: "simp-chinese-formal") == expected,
                "simp-chinese-formal(\(value))"
            )
        }

        // trad-chinese-formal: 零壹貳參肆伍陸柒捌玖 + 拾佰仟, negative = 負
        let tradFormalCases: [(Int, String)] = [
            (-1001, "負壹仟零壹"),
            (0, "零"),
            (10, "壹拾"),
            (2368, "貳仟參佰陸拾捌"),
            (10000, "一〇〇〇〇"),
        ]
        for (value, expected) in tradFormalCases {
            #expect(
                CounterStyle.text(for: value, in: "trad-chinese-formal") == expected,
                "trad-chinese-formal(\(value))"
            )
        }
    }

    @Test func formatsEthiopicNumericPerSpec() {
        let cases: [(Int, String)] = [
            // Out-of-range (< 1) falls back to decimal
            (-5, "-5"),
            (0, "0"),
            // Spec base case & basic values
            (1, "፩"),
            (2, "፪"),
            (9, "፱"),
            (10, "፲"),
            (11, "፲፩"),
            (99, "፺፱"),
            // Leading-one suppression and odd/even separators ፻ / ፼
            (100, "፻"),
            (101, "፻፩"),
            (110, "፻፲"),
            (200, "፪፻"),
            (1000, "፲፻"),
            (10000, "፼"),
            (10001, "፼፩"),
            (10100, "፼፻"),
            (10101, "፼፻፩"),
            (100_000, "፲፼"),
            (1_000_000, "፻፼"),
            (78_000_000, "፸፰፻፼"),
            (78_010_092, "፸፰፻፩፼፺፪"),
            (100_000_000, "፼፼"),
        ]
        for (value, expected) in cases {
            #expect(
                CounterStyle.text(for: value, in: "ethiopic-numeric") == expected,
                "ethiopic-numeric(\(value))"
            )
        }
        #expect(CounterStyle.affixes(for: "ethiopic-numeric") == ("", "/ "))
        #expect(CounterStyle.named("ethiopic-numeric")?.speakAs == "numbers")
    }

    @Test func supportsCounterStyleExtendsFallbackAndListStyleTypeValidation() {
        let sheet = StyleSheet(
            """
            @counter-style custom-jp {
                system: extends japanese-informal;
                prefix: "[";
                suffix: "] ";
                range: 1 20;
                fallback: ethiopic-numeric;
            }
            @counter-style custom-cjk {
                system: extends cjk-ideographic;
                negative: "(" ")";
            }
            @counter-style custom-eth {
                system: extends ethiopic-numeric;
                range: auto;
                fallback: simp-chinese-informal;
            }
            """,
            viewportWidth: 400
        )
        let custom = sheet.counterStyles
        #expect(CounterStyle.text(for: 12, in: "custom-jp", custom: custom) == "十二")
        #expect(CounterStyle.affixes(for: "custom-jp", custom: custom) == ("[", "] "))
        // Out of custom-jp range (1..20) -> falls back to ethiopic-numeric
        #expect(CounterStyle.text(for: 100, in: "custom-jp", custom: custom) == "፻")
        // Out of both custom-jp and ethiopic-numeric (< 1) -> falls back to decimal
        #expect(CounterStyle.text(for: 0, in: "custom-jp", custom: custom) == "0")

        // Extends cjk-ideographic alias with custom negative affixes
        #expect(CounterStyle.text(for: -101, in: "custom-cjk", custom: custom) == "(一百零一)")
        #expect(CounterStyle.affixes(for: "custom-cjk", custom: custom) == ("", "、"))

        // Extends ethiopic-numeric with fallback to simp-chinese-informal for 0 and negatives
        #expect(CounterStyle.text(for: 100, in: "custom-eth", custom: custom) == "፻")
        #expect(CounterStyle.text(for: 0, in: "custom-eth", custom: custom) == "零")
        #expect(CounterStyle.text(for: -11, in: "custom-eth", custom: custom) == "负十一")

        // Predefined names normalize to lowercase in list-style-type
        for name in [
            "japanese-informal", "japanese-formal",
            "korean-hangul-formal", "korean-hanja-informal", "korean-hanja-formal",
            "simp-chinese-informal", "simp-chinese-formal",
            "trad-chinese-informal", "trad-chinese-formal",
            "cjk-ideographic", "ethiopic-numeric",
        ] {
            #expect(StyleSheet.propertyValue(name.uppercased(), for: "list-style-type") == name)
        }
    }
}
