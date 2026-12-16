import CoreGraphics
import DOM
import HTML
import Layout
import Testing

@Suite struct SizingTests {
    @Test(
        "Preferred aspect ratios transfer the definite size and reserve space in normal flow",
        arguments: [
            ("width:84px; --ratio:7 / 3; aspect-ratio:var(--ratio)", 96, 48),
            ("width:84px; aspect-ratio:7/3; box-sizing:border-box", 84, 36),
            ("height:21px; aspect-ratio:2", 54, 33),
            ("width:80px; aspect-ratio:auto 2; box-sizing:border-box", 80, 46),
            ("width:70px; height:13px; aspect-ratio:4/3", 82, 25),
            ("width:80px; aspect-ratio:2; aspect-ratio:1/-3", 92, 52),
            ("width:80px; aspect-ratio:2; aspect-ratio:1/0", 92, 12),
        ]
    )
    func preferredSize(style: String, width: Int, height: Int) throws {
        let document = HTMLParser.parse("<div></div><div></div>")
        let blocks = document.descendants.filter { $0.tag == "div" }
        let result = LayoutEngine.render(
            document,
            css: "div:first-child { padding:6px; \(style) }",
            viewport: CGSize(width: 240, height: 180)
        )
        let first = try #require(result.frames[ObjectIdentifier(blocks[0])])
        let second = try #require(result.frames[ObjectIdentifier(blocks[1])])
        #expect(first.size == CGSize(width: width, height: height))
        #expect(second.minY == first.minY + Double(height))
    }

    @Test func htmlDimensionHintsAcceptNumbersWhereCSSLengthsDoNot() throws {
        let document = HTMLParser.parse(
            """
            <img width="46" height="12" style="width:37">
            <img width="25%" height="12" style="height:18px">
            """
        )
        let result = LayoutEngine.render(
            document,
            css: "body { margin:0 } img { display:block }",
            viewport: CGSize(width: 240, height: 120)
        )
        let sizes = document.descendants.filter { $0.tag == "img" }.compactMap {
            result.frames[ObjectIdentifier($0)]?.size
        }
        #expect(sizes == [CGSize(width: 46, height: 12), CGSize(width: 60, height: 18)])
    }

    @Test func replacedElementPrefersItsNaturalRatioOnlyWithAuto() throws {
        let document = HTMLParser.parse(
            """
            <svg viewBox="0 0 5 2"></svg>
            <svg viewBox="0 0 5 2"></svg>
            <svg viewBox="0 0 5 2"></svg>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                svg { display:block; width:60px; aspect-ratio:3 / 2 }
                svg + svg { aspect-ratio:3 / 2 auto }
                svg:last-child { width:auto; height:16px }
                """,
            viewport: CGSize(width: 160, height: 160)
        )
        let sizes = document.descendants.filter { $0.tag == "svg" }.compactMap {
            result.frames[ObjectIdentifier($0)]?.size
        }
        #expect(
            sizes == [
                CGSize(width: 60, height: 40), CGSize(width: 60, height: 24), CGSize(width: 40, height: 16),
            ]
        )
    }
}
