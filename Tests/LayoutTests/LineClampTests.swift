import CSS
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

/// Text in Menlo 16px, where every character is one column wide, in lines of 20px.
@Suite("Line clamping and legacy flexible boxes")
struct LineClampTests {
    @Test(
        arguments: [
            ("aa bb cc dd", 2, 40.0, ["aa bb", "cc dd"]),
            ("aa bb cc dd ee", 2, 40, ["aa bb", "cc d…", "ee"]),
            ("a<br>b<br>c", 2, 40, ["a", "b…", "c"]),
            ("aa bb cc dd ee", 1, 20, ["aa b…", "cc dd", "ee"]),
            // The lines of every block count, and an ellipsis shows that a block follows.
            ("<div><p>a</p></div><p>b</p><p>c</p>", 2, 40, ["a", "b…", "c"]),
            ("<p>a</p><p>b</p><p></p>", 2, 40, ["a", "b…"]),
            ("<p>a</p><p>b</p>", 2, 40, ["a", "b"]),
            ("aa <i>bb cc</i> dd ee", 2, 40, ["aa bb", "cc d…", "ee"]),
            // Another formatting context has its own lines.
            ("<div style='overflow:hidden'>a<br>b</div>c<br>d<br>e", 2, 80, ["a", "b", "c", "d…", "e"]),
            // The block of the last line keeps its padding, and the next one follows it.
            ("<p style='padding:5px 0'>a<br>b<br>c</p><p>d</p>", 2, 50, ["a", "b…", "c", "d"]),
            // Boxes out of flow do not follow the line.
            ("a<br>b<i style='position:absolute'>c</i>", 2, 40, ["a", "b", "c"]),
            ("aaaaaaaa bb", 1, 20, ["aaaa…", "bb"]),
        ] as [(String, Int, Double, [String])]
    )
    func linesAfterTheLimitTakeNoRoom(content: String, count: Int, height: Double, lines: [String]) {
        let box = box(
            content,
            "display:-webkit-box; -webkit-box-orient:vertical; -webkit-line-clamp:\(count)"
        )
        #expect(abs(box.frame.height - height) < 0.01)
        #expect(paintedLines(in: box).sorted() == lines.sorted())
    }

    @Test(arguments: [
        "display:block; -webkit-box-orient:vertical", "display:-webkit-box",
        "display:flex; -webkit-box-orient:vertical",
        "display:-webkit-box; -webkit-box-orient:horizontal",
    ])
    func otherBoxesShowEveryLine(style: String) {
        let box = box("aa bb cc dd ee", "\(style); -webkit-line-clamp:2")
        #expect(abs(box.frame.height - 60) < 0.01)
        #expect(paintedLines(in: box) == ["aa bb", "cc dd", "ee"])
    }

    @Test func clampedLinesScrollAndKeepADefiniteHeight() {
        let clamp = "display:-webkit-box; -webkit-box-orient:vertical; -webkit-line-clamp:1"
        let clamped = box("a<br>b<br>c", clamp + "; overflow:hidden; padding:3px 0")
        #expect(abs(clamped.frame.height - 26) < 0.01 && abs(clamped.overflowExtent.height - 40) < 0.01)
        let tall = box("a<br>b<br>c", clamp + "; height:50px")
        #expect(tall.frame.height == 50 && paintedLines(in: tall) == ["a…", "b", "c"])
    }

    /// The box stands on its last visible line, 20px above the hidden one.
    @Test func hiddenLinesDoNotAlignAnInlineBox() {
        let style = "display:-webkit-inline-box; -webkit-box-orient:vertical; -webkit-line-clamp:1"
        let box = box("a<b style='\(style); width:12px'>b c</b>", "")
        let baselines = box.lines.compactMap { [$0].textBaseline() }
        #expect(baselines.count == 1 && abs(box.frame.height - 20) < 0.01)
        #expect(abs(box.children.last?.frame.minY ?? 9) < 0.01)
    }

    /// The ellipsis takes one column at the left end of the text.
    @Test func ellipsisFollowsTheDirection() throws {
        let clamp = "display:-webkit-box; -webkit-box-orient:vertical; -webkit-line-clamp:1"
        for (content, expected) in [("aa<br>b", 2.2), ("aaaaa<br>b", 0.2)] {
            let box = box(content, clamp + "; direction:rtl")
            let command = try #require(marker(in: box))
            #expect(abs(command / column - expected) < 0.05)
        }
        let centered = try #require(marker(in: box("aaa<br>b", clamp + "; text-align:center")))
        #expect(abs(centered / column - 4.1) < 0.05)
    }

    /// Each expected item is its position and width in columns, or in pixels along the block axis.
    @Test(arguments: [
        (
            "<p>a</p><p>bb</p>", "",
            [CGRect(x: 0, y: 0, width: 1, height: 40), CGRect(x: 1, y: 0, width: 2, height: 40)]
        ),
        (
            "<p>a</p><p>b</p>", "-webkit-box-pack:justify; -webkit-box-align:end",
            [
                CGRect(x: 0, y: 20, width: 1, height: 20), CGRect(x: 4.2, y: 20, width: 1, height: 20),
            ]
        ),
        (
            "<p>a</p><p>b</p>", "-webkit-box-orient:vertical; -webkit-box-align:center",
            [
                CGRect(x: 2.1, y: 0, width: 1, height: 20), CGRect(x: 2.1, y: 20, width: 1, height: 20),
            ]
        ),
        (
            "<p style='-webkit-box-flex:1'>a</p><p>b</p>", "",
            [
                CGRect(x: 0, y: 0, width: 4.2, height: 40), CGRect(x: 4.2, y: 0, width: 1, height: 40),
            ]
        ),
        (
            "<p style='-webkit-box-ordinal-group:2'>a</p><p>bb</p>", "",
            [
                CGRect(x: 2, y: 0, width: 1, height: 40), CGRect(x: 0, y: 0, width: 2, height: 40),
            ]
        ),
        // The container alone aligns its items.
        (
            "<p style='align-self:end'>a</p><p>bb</p>", "",
            [CGRect(x: 0, y: 0, width: 1, height: 40), CGRect(x: 1, y: 0, width: 2, height: 40)]
        ),
        // Items wrap at the width of the box, and then stay as wide.
        (
            "<p>aa bb cc</p><p>dd</p>", "",
            [
                CGRect(x: 0, y: 0, width: 5.2, height: 40), CGRect(x: 5.2, y: 0, width: 2, height: 40),
            ]
        ),
        // Adjoining inline children are one item.
        (
            "a <b>b</b><p>c</p>", "-webkit-box-pack:end",
            [
                CGRect(x: 1.2, y: 0, width: 3, height: 40), CGRect(x: 4.2, y: 0, width: 1, height: 40),
            ]
        ),
    ])
    func legacyItemsDivideTheBox(content: String, style: String, expected: [CGRect]) {
        let box = box(content, "display:-webkit-box; height:40px; \(style)")
        #expect(box.children.count == expected.count)
        for (child, rect) in zip(box.children, expected) {
            let frame = child.frame
            #expect(
                abs(frame.minX / column - rect.minX) < 0.05 && abs(frame.width / column - rect.width) < 0.05
            )
            #expect(abs(frame.minY - rect.minY) < 0.01 && abs(frame.height - rect.height) < 0.01)
        }
    }

    private let column = 16 * 1233.0 / 2048

    private func box(_ content: String, _ style: String) -> Box {
        let layout = LayoutEngine(
            HTMLParser.parse("<!doctype html><section>\(content)</section>"),
            css: """
                body, p { margin:0; font:16px/20px Menlo }
                b, i { font-weight:400; font-style:normal }
                section { position:relative; width:\(5.2 * column)px; \(style) }
                """,
            viewport: CGSize(width: 400, height: 200),
            images: [:],
            fonts: [:]
        )
        var result = layout.root
        layout.root.visitStyleTree { if $0.node.tag == "section" { result = $0 } }
        return result
    }

    /// The text that each block paints, one string for each line.
    private func paintedLines(in root: Box) -> [String] {
        var result: [(y: Double, text: String)] = []
        func visit(_ box: Box, _ top: Double) {
            var texts: [Double: String] = [:]
            for case .text(let text, _, _, let origin, _) in box.ellipsized?.lines ?? box.lines {
                texts[origin.y, default: ""] += text
            }
            result += texts.map { (top + $0.key, $0.value.trimmingCharacters(in: .whitespaces)) }
            for child in box.children { visit(child, top + child.frame.minY) }
        }
        visit(root, 0)
        return result.sorted { $0.y < $1.y }.map(\.text)
    }

    private func marker(in box: Box) -> Double? {
        for case .text("…", _, _, let origin, _) in box.ellipsized?.lines ?? [] { return origin.x }
        return nil
    }
}
