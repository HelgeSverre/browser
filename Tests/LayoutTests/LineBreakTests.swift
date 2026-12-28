import CSS
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("Line breaking")
struct LineBreakTests {
    /// Every character is one column wide in Menlo, and an ideograph takes at most two.
    @Test(arguments: [
        // A long word leaves the line with a break opportunity before it divides.
        ("ab cdefghij", "overflow-wrap:break-word", 4, ["ab", "cdef", "ghij"]),
        ("ab cdefghij", "overflow-wrap:anywhere", 4, ["ab", "cdef", "ghij"]),
        ("ab cdefghij", "word-wrap:break-word", 4, ["ab", "cdef", "ghij"]),
        ("ab cdefghij", "word-break:break-word", 4, ["ab", "cdef", "ghij"]),
        ("ab<b>cdefg</b>", "overflow-wrap:break-word", 4, ["abcd", "efg"]),
        ("ab cdefghij", "", 4, ["ab", "cdefghij"]),
        // A closing edge moves to the next line with the character before it.
        ("<b style='padding:0 1ch'>abcde</b>", "overflow-wrap:break-word", 6, ["abcd", "e"]),
        ("<b style='padding:0 1ch'>abcd<i>e</i></b>", "overflow-wrap:break-word", 6, ["abcd", "e"]),
        // The innermost box around both characters controls an emergency break too.
        ("ab<nobr>cdefgh</nobr>", "overflow-wrap:break-word", 6, ["ab", "cdefgh"]),
        ("<nobr>ab cd</nobr><nobr>ef gh</nobr>", "overflow-wrap:break-word", 6, ["ab cd", "ef gh"]),
        ("abcd<b style='overflow-wrap:normal'>efgh</b>", "overflow-wrap:break-word", 4, ["abcd", "efgh"]),
        (
            "<nobr>abc<b style='white-space:normal'>def</b></nobr>", "overflow-wrap:anywhere", 3,
            ["abcd", "ef"]
        ),
        ("ab<nobr>&#x301;cd</nobr>", "overflow-wrap:break-word", 2, ["a", "b\u{301}cd"]),
        // These add ordinary opportunities, so they fill the line instead.
        ("ab cdefgh", "word-break:break-all", 4, ["ab c", "defg", "h"]),
        ("ab cdefgh", "line-break:anywhere", 4, ["ab c", "defg", "h"]),
        ("abc, def", "word-break:break-all", 3, ["ab", "c,", "def"]),
        ("abc, def", "line-break:anywhere", 3, ["abc", ", d", "ef"]),
        // They keep a conjunct and a decomposed syllable whole.
        ("क्षक्ष", "word-break:break-all", 1, ["क्ष", "क्ष"]),
        (
            "&#x1112;&#x1161;&#x11AB;&#x1100;&#x116E;&#x11A8;", "word-break:break-all", 2,
            ["\u{1112}\u{1161}\u{11AB}", "\u{1100}\u{116E}\u{11A8}"]
        ),
        // Text can fill its box exactly.
        ("ab cd", "width:5ch", 5, ["ab cd"]),
        // Preserved spaces hang, except for break-spaces, where each takes room.
        ("ab  cd  ef", "white-space:pre-wrap", 4, ["ab  ", "cd  ", "ef"]),
        ("abcd    ef", "white-space:pre-wrap", 4, ["abcd    ", "ef"]),
        ("abcd   e", "white-space:break-spaces", 5, ["abcd ", "  e"]),
        ("ab cd", "white-space:break-spaces", 2, ["ab ", "cd"]),
        ("ab  cd", "white-space:pre", 4, ["ab  cd"]),
        ("abc <b style='white-space:pre-wrap'> def</b>", "", 3, ["abc ", "def"]),
        ("abc <b style='white-space:nowrap'> def</b>", "white-space:pre-wrap", 5, ["abc ", "def"]),
        ("abc <b style='white-space:nowrap'> def</b>", "white-space:break-spaces", 4, ["abc ", "def"]),
        // The box that holds a space or both sides of a boundary controls the break.
        ("ab <span style='white-space:nowrap'>cd ef</span>", "", 5, ["ab", "cd ef"]),
        ("abc<span style='white-space:nowrap'> de</span>", "", 4, ["abc de"]),
        ("<span style='white-space:nowrap'>abc </span>de", "", 4, ["abc de"]),
        ("ab<b> cd</b>", "", 4, ["ab", "cd"]),
        // An opening edge moves to the next line with the text after it.
        ("日本<b style='padding:0 2ch'>日</b>", "", 4, ["日本", "日"]),
        ("ab<wbr>cd", "", 3, ["ab", "cd"]),
        ("ab<wbr>cd", "white-space:nowrap", 3, ["ab", "cd"]),
        ("ab&#x200B;cd", "", 3, ["ab\u{200B}", "cd"]),
        ("ab&#x200B;cd", "white-space:nowrap", 3, ["ab\u{200B}cd"]),
        // Unicode line breaking.
        ("ab?cd", "", 3, ["ab?", "cd"]),
        ("ab—cd", "", 3, ["ab—", "cd"]),
        ("ab/cd", "", 3, ["ab/cd"]),
        ("ab(cd)", "", 3, ["ab(cd)"]),
        ("ab|cd", "", 3, ["ab|cd"]),
        ("ab-cd", "", 3, ["ab-", "cd"]),
        ("ab-12", "", 3, ["ab-", "12"]),
        ("ab--cd", "", 4, ["ab--", "cd"]),
        ("-abcd", "", 3, ["-abcd"]),
        ("abcd-", "", 3, ["abcd-"]),
        ("1.2.3", "", 3, ["1.2.3"]),
        ("2026-12-28", "", 5, ["2026-", "12-28"]),
        ("2026-12-289", "", 5, ["2026-", "12-", "289"]),
        ("日|本", "", 3, ["日|", "本"]),
        ("日本日本", "", 4, ["日本", "日本"]),
        ("日本。日", "", 4, ["日", "本。", "日"]),
        ("日本<b>。</b>日", "", 4, ["日", "本。", "日"]),
        ("日<b>本日</b>", "", 4, ["日本", "日"]),
        ("日本日 本", "word-break:keep-all", 4, ["日本日", "本"]),
        ("日本ー日", "line-break:strict", 4, ["日", "本ー", "日"]),
        ("日本ー日", "", 4, ["日本", "ー日"]),
        // Chinese and Japanese text relaxes more punctuation.
        ("<b lang=ja>日本・日</b>", "line-break:loose", 4, ["日本", "・日"]),
        ("<b lang=ja><span style='color:inherit'>日本・日</span></b>", "line-break:loose", 4, ["日本", "・日"]),
        (
            "<b lang=ja><i style='display:contents' lang=en>日本・日</i></b>", "line-break:loose", 4,
            ["日", "本・", "日"]
        ),
        ("<b lang=ja>日本・日</b>", "line-break:normal", 4, ["日", "本・", "日"]),
        ("日本・日", "line-break:loose", 4, ["日", "本・", "日"]),
        ("<b lang=ja>日本〜日</b>", "line-break:normal", 4, ["日本", "〜日"]),
        ("<b lang=ja>日本〜日</b>", "line-break:strict", 4, ["日", "本〜", "日"]),
        // Soft hyphens.
        ("ab&shy;cd", "", 3, ["ab\u{AD}\u{2010}", "cd"]),
        ("ab&shy;cd", "", 4, ["ab\u{AD}cd"]),
        ("ab&shy;<b>cd</b>", "", 3, ["ab\u{AD}\u{2010}", "cd"]),
        ("ab&shy;cd", "hyphens:none", 3, ["ab\u{AD}cd"]),
        ("ab&shy;cd", "hyphenate-character:'='", 3, ["ab\u{AD}=", "cd"]),
        ("ab&shy; cd", "", 3, ["ab\u{AD}", "cd"]),
        // The hyphen needs room too.
        ("ab&shy;cd&shy;ef", "", 4, ["ab\u{AD}\u{2010}", "cd\u{AD}ef"]),
        ("a&shy;b&shy;<b>cd</b>", "", 2, ["a\u{AD}\u{2010}", "b\u{AD}\u{2010}", "cd"]),
        ("ab&shy;<b>cd</b>", "", 2, ["ab\u{AD}\u{2010}", "cd"]),
        ("ab&shy;<b>cd</b>", "overflow-wrap:break-word", 2, ["a", "b\u{AD}\u{2010}", "cd"]),
        ("ab&shy;cd", "overflow-wrap:break-word", 2, ["a", "b\u{AD}\u{2010}", "cd"]),
    ])
    func linesEndAtAllowedPositions(content: String, style: String, columns: Int, expected: [String]) {
        #expect(lines(content, style: style, columns: columns) == expected)
    }

    @Test func scriptsWithoutSpacesWrapBetweenWords() {
        let text = "สวัสดีชาวโลกยินดีต้อนรับ"
        let result = lines(text, style: "", columns: 8)
        #expect(result.count > 1)
        #expect(result.joined() == text)
    }

    @Test(arguments: ["balance", "pretty"])
    func dividedWordsKeepTheirTextInEvenedLines(wrap: String) {
        for text in ["日本日本日", "ab cdefghijklm no", "ab&shy;cd ef gh"] {
            let style = "overflow-wrap:break-word; text-wrap:\(wrap)"
            let greedy = lines(text, style: "overflow-wrap:break-word", columns: 4)
            #expect(lines(text, style: style, columns: 4).joined() == greedy.joined())
        }
    }

    /// Trailing spaces hang after a soft break. At the end of the block they
    /// take the room that is left.
    @Test func hangingSpacesDoNotMoveAlignedText() {
        func positions(_ whiteSpace: String, _ text: String) -> [CGFloat] {
            let style = "text-align:center; white-space:\(whiteSpace)"
            return runs(text, style: style, columns: 6).filter { $0.text != "  " && $0.text != " " }
                .map(\.origin.x)
        }
        #expect(positions("pre-wrap", "abcd  ef") == positions("normal", "abcd  ef"))
        let trailing = positions("pre-wrap", "ab  ")
        let filled = positions("normal", "ab..")
        #expect(trailing == filled)
    }

    @Test(arguments: [
        ("ab cdef", "overflow-wrap:break-word", 4), ("ab cdef", "word-break:break-word", 1),
        ("ab cdef", "line-break:anywhere", 1), ("ab cdef", "word-break:break-all", 1),
        ("abc  d", "white-space:pre-wrap", 3), ("abc  d", "white-space:break-spaces", 4),
        ("ab&shy;cde", "", 3), ("abc&shy;de", "", 4), ("abc&shy;de", "hyphens:none", 5),
        ("abc?de", "", 4), ("<nobr>abc<wbr>de</nobr>", "white-space:nowrap", 3),
    ])
    func minContentWidthIsTheWidestUnbreakableText(content: String, style: String, columns: Int) throws {
        let width = try minContentWidth(content, style: style)
        let reference = try minContentWidth(String(repeating: "x", count: columns), style: "")
        #expect(abs(width - reference) < 0.1)
    }

    @Test func minContentWidthOfIdeographsIsOneCharacter() throws {
        let one = try minContentWidth("日", style: "")
        #expect(try minContentWidth("日本日本", style: "") == one)
        #expect(try minContentWidth("日本日本", style: "word-break:keep-all") > one * 3)
    }

    @Test func drawnHyphensStayOutOfTheDocumentText() throws {
        let layout = layout("<section>ab&shy;cd <b>ef</b></section>", style: "", columns: 3)
        let selection = try #require(layout.selectAllText())
        #expect(layout.selectedText(in: selection) == "ab\u{AD}cd ef")
        #expect(layout.matches(for: "\u{2010}").isEmpty)
        // The fragments still belong to their own runs after the hyphen.
        let highlighted = layout.selectionFragments(for: selection, scroll: 0)
        #expect(highlighted.map(\.runIndex) == [0, 2, 3])
    }

    @Test func automaticHyphenationFollowsLangAndLimits() throws {
        // English `lang=en` with `hyphens: auto` breaks with a trailing hyphen.
        let autoLines = lines(
            "<span lang=en>internationalization</span>",
            style: "hyphens:auto",
            columns: 8
        )
        #expect(autoLines.count > 1)
        #expect(autoLines.dropLast().allSatisfy { $0.hasSuffix("\u{2010}") })
        #expect(
            autoLines.map { $0.replacingOccurrences(of: "\u{2010}", with: "") }.joined()
                == "internationalization"
        )

        // Custom `hyphenate-character` applies to automatic breaks too.
        let customLines = lines(
            "<span lang=en>internationalization</span>",
            style: "hyphens:auto; hyphenate-character:'-'",
            columns: 8
        )
        #expect(customLines.count > 1)
        #expect(customLines.dropLast().allSatisfy { $0.hasSuffix("-") })

        // Missing or unknown `lang`, `hyphens: manual`, `hyphens: none`, and `line-break: anywhere`
        // do not insert automatic hyphens.
        #expect(lines("internationalization", style: "hyphens:auto", columns: 8) == ["internationalization"])
        #expect(
            lines("<span lang=xx-ZZ>internationalization</span>", style: "hyphens:auto", columns: 8)
                == ["internationalization"]
        )
        #expect(
            lines("<span lang=en>internationalization</span>", style: "hyphens:manual", columns: 8)
                == ["internationalization"]
        )
        #expect(
            lines("<span lang=en>internationalization</span>", style: "hyphens:none", columns: 8)
                == ["internationalization"]
        )
        #expect(
            lines(
                "<span lang=en>ab&shy;cd</span>",
                style: "hyphens:none",
                columns: 3
            ) == ["ab\u{AD}cd"]
        )
        let anywhereLines = lines(
            "<span lang=en>internationalization</span>",
            style: "hyphens:auto; line-break:anywhere",
            columns: 8
        )
        #expect(anywhereLines.allSatisfy { !$0.contains("\u{2010}") })

        // `hyphenate-limit-chars`: 1/2/3-value minimums (word, before, after).
        #expect(
            lines(
                "<span lang=en>internationalization</span>",
                style: "hyphens:auto; hyphenate-limit-chars:25",
                columns: 8
            ) == ["internationalization"]
        )
        let beforeLimited = lines(
            "<span lang=en>internationalization</span>",
            style: "hyphens:auto; hyphenate-limit-chars:5 8",
            columns: 8
        )
        #expect(beforeLimited.first == "internationalization" || beforeLimited.first!.dropLast().count >= 8)
        let afterLimited = lines(
            "<span lang=en>internationalization</span>",
            style: "hyphens:auto; hyphenate-limit-chars:5 2 10",
            columns: 12
        )
        if afterLimited.count > 1 {
            #expect(afterLimited.last!.count >= 10)
        }
        // Soft hyphens take precedence inside a word.
        #expect(
            lines(
                "<span lang=en>super&shy;internationalization</span>",
                style: "hyphens:auto",
                columns: 8
            ) == ["super\u{AD}\u{2010}", "internationalization"]
        )

        // Surrounding punctuation preserves automatic hyphenation on the word run.
        let punctuated = lines(
            "<span lang=en>(internationalization)</span>",
            style: "hyphens:auto",
            columns: 9
        )
        #expect(punctuated.count > 1)
        #expect(punctuated.dropLast().allSatisfy { $0.hasSuffix("\u{2010}") })

        // Automatic hyphens stay out of document text / selection.
        let doc = layout("<section lang=en>internationalization</section>", style: "hyphens:auto", columns: 8)
        let selection = try #require(doc.selectAllText())
        #expect(doc.selectedText(in: selection) == "internationalization")
        #expect(doc.matches(for: "\u{2010}").isEmpty)

        // `min-content` sizing stays unaffected by automatic hyphenation.
        let plainMin = try minContentWidth("<span lang=en>internationalization</span>", style: "")
        let autoMin = try minContentWidth("<span lang=en>internationalization</span>", style: "hyphens:auto")
        #expect(abs(autoMin - plainMin) < 0.1)
    }

    @Test("ASCII line-break fast path covers hyphen and punctuation boundaries")
    func asciiLineBreakFastPath() {
        #expect(LineBreakRules.asciiOpportunities(in: "alpha-beta") == [6])
        #expect(LineBreakRules.asciiOpportunities(in: "alpha-12") == [6])
        #expect(LineBreakRules.asciiOpportunities(in: "alpha--beta") == [7])
        #expect(LineBreakRules.asciiOpportunities(in: "2026-12-28") == [5, 8])
        #expect(LineBreakRules.asciiOpportunities(in: "-alpha") == [])
        #expect(LineBreakRules.asciiOpportunities(in: "alpha-") == [])
        #expect(LineBreakRules.asciiOpportunities(in: "1.2.3") == [])
        #expect(LineBreakRules.asciiOpportunities(in: "a:b/c") == [])
        #expect(LineBreakRules.asciiOpportunities(in: "a?b") == nil)
        #expect(LineBreakRules.asciiOpportunities(in: "a(b)") == nil)
        #expect(LineBreakRules.asciiOpportunities(in: "a.-b") == nil)
        #expect(LineBreakRules.asciiOpportunities(in: "a-b", includeHyphenBreaks: false) == nil)
        #expect(LineBreakRules.asciiOpportunities(in: "a\u{00A0}b") == nil)
    }

    private func layout(_ html: String, style: String, columns: Int) -> LayoutEngine {
        LayoutEngine(
            HTMLParser.parse("<!doctype html>\(html)"),
            css: """
                body { margin:0; font:16px/20px Menlo }
                b { font-weight:400 }
                section { width:\(Double(columns) + 0.3)ch; \(style) }
                """,
            viewport: CGSize(width: 400, height: 400),
            images: [:],
            fonts: [:]
        )
    }

    private func runs(_ content: String, style: String, columns: Int) -> [(text: String, origin: CGPoint)] {
        let layout = layout("<section>\(content)</section>", style: style, columns: columns)
        var result: [(text: String, origin: CGPoint)] = []
        layout.root.visitStyleTree { box in
            for source in box.textSources {
                guard case .text(let text, _, _, let origin, _) = source.command else { continue }
                result.append((text, origin))
            }
        }
        return result
    }

    /// The text on each line, including drawn hyphens.
    private func lines(_ content: String, style: String, columns: Int) -> [String] {
        Dictionary(grouping: runs(content, style: style, columns: columns), by: \.origin.y)
            .sorted { $0.key < $1.key }
            .map { $0.value.map(\.text).joined() }
    }

    private func minContentWidth(_ content: String, style: String) throws -> Double {
        let document = HTMLParser.parse(
            "<!doctype html><table cellpadding=0 cellspacing=0 style='width:1px'><td><i>\(content)</i></table>"
        )
        let layout = LayoutEngine(
            document,
            css: "body { margin:0; font:16px/20px Menlo } i { font-style:normal; \(style) }",
            viewport: CGSize(width: 400, height: 400),
            images: [:],
            fonts: [:]
        )
        let cell = try #require(document.descendants.first { $0.tag == "td" })
        return Double(try #require(layout.clientBoxes(scroll: 0)[ObjectIdentifier(cell)]?.rects.first).width)
    }
}
