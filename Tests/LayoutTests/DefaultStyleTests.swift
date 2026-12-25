import CoreText
import Foundation
import Graphics
import HTML
import Testing

@testable import DOM
@testable import Layout

/// HTML §15.3, the presentation of elements without author styles.
@Suite("Default styles of HTML elements")
struct DefaultStyleTests {
    private func boxes(_ html: String, css: String = "") -> [String: Box] {
        let document = HTMLParser.parse("<!doctype html>" + html)
        let layout = LayoutEngine(
            document,
            css: "body { margin:0 }" + css,
            viewport: CGSize(width: 400, height: 300),
            images: [:],
            fonts: [:]
        )
        var result: [String: Box] = [:]
        func visit(_ box: Box) {
            if result[box.node.tag] == nil { result[box.node.tag] = box }
            box.children.forEach(visit)
        }
        visit(layout.root)
        return result
    }

    @Test(arguments: [
        ("small", "font-size", "13.333"), ("big", "font-size", "19.2"), ("sub", "font-size", "13.333"),
        ("sub", "vertical-align", "sub"), ("sup", "font-size", "13.333"), ("sup", "vertical-align", "super"),
        ("cite", "font-style", "italic"), ("dfn", "font-style", "italic"), ("var", "font-style", "italic"),
        ("tt", "font-family", "monospace"), ("mark", "background-color", "yellow"),
        ("mark", "color", "black"), ("abbr title=x", "text-decoration-line", "underline"),
        ("abbr title=x", "text-decoration-style", "dotted"), ("abbr", "text-decoration-line", ""),
        ("nobr", "text-wrap-mode", "nowrap"), ("b", "font-weight", "900"), ("strong", "font-weight", "900"),
    ])
    func phrasingElements(element: String, property: String, expected: String) throws {
        // `bolder` than 700 is 900.
        let tag = try #require(element.split(separator: " ").first.map(String.init))
        let box = try #require(
            boxes("<p><\(element)>x</\(tag)>", css: "p { font-weight:700; color:red }")[tag]
        )
        #expect(box[property].hasPrefix(expected) && (!expected.isEmpty || box[property].isEmpty))
    }

    @Test func monospaceFollowsAParentThatFixesItsSize() throws {
        let document = HTMLParser.parse("<p><tt>x</tt>")
        let layout = LayoutEngine(
            document,
            css: "p { font-size:medium } [data-fixed] { font-size:16px }",
            viewport: CGSize(width: 400, height: 300),
            images: [:],
            fonts: [:]
        )
        // The size of the paragraph stays the same, but the one of its child does not derive from it.
        let paragraph = try #require(document.descendants.first { $0.tag == "p" })
        paragraph.attributes["data-fixed"] = ""
        #expect(layout.updateAttributeStyles() == .rebuild)
    }

    @Test(arguments: [
        // The body is 400px wide. The borders add 2px to the content.
        ("", 0.0, 400.0, 2.0), ("size=1", 0, 400, 1), ("size=5", 0, 400, 5), ("size=0", 0, 400, 1),
        ("size=-3", 0, 400, 2), ("width=98", 150, 100, 2), ("width=98 align=LEFT", 0, 100, 2),
        ("width=50% align=right", 198, 202, 2), ("width=98 size=10 color=red align=center", 150, 100, 10),
        ("size=10 style='height:20px; border-width:3px'", 0, 400, 26),
    ])
    func horizontalRules(attributes: String, x: Double, width: Double, height: Double) throws {
        let rule = try #require(boxes("<hr \(attributes)>")["hr"])
        #expect(rule.frame == CGRect(x: x, y: rule.frame.minY, width: width, height: height))
        #expect(rule.margin.top == 8 && rule.margin.bottom == 8)
    }

    @Test(arguments: [
        ("", SIMD4<Float>(0.5, 0.5, 0.5, 1), false), ("noshade", SIMD4(0.5, 0.5, 0.5, 1), true),
        ("color=red", SIMD4(1, 0, 0, 1), true), ("color=red style='color:blue'", SIMD4(0, 0, 1, 1), true),
        ("color=transparent", SIMD4(0.5, 0.5, 0.5, 1), true),
    ])
    func ruleColors(attributes: String, color: SIMD4<Float>, isFilled: Bool) throws {
        let rule = try #require(boxes("<hr \(attributes)>")["hr"])
        for channel in 0..<4 { #expect(abs(rule.color[channel] - color[channel]) < 0.01) }
        #expect(rule["border-top-style"] == (isFilled ? "solid" : "inset"))
        #expect((rule.backgroundColor?.w ?? 0) == (isFilled ? 1 : 0))
    }

    @Test(arguments: [
        ("", "center"), ("table { text-align:right }", "right"), ("tr { text-align:left }", "left"),
        ("table { text-align:right } tr { text-align:start }", "center"),
        ("table { text-align:end }", "end"), ("th { text-align:match-parent }", "left"),
        ("th { text-align:end }", "end"),
    ])
    func headerCellsAreCenteredUnlessTheParentIsAligned(css: String, expected: String) throws {
        let tree = boxes("<table><caption>x</caption><tr><th>x</table>", css: css)
        #expect(tree["th"]?["text-align"] == expected)
        #expect(tree["th"]?["font-weight"] == "700")
        #expect(tree["caption"]?["text-align"] == "center")
    }

    @Test(arguments: ["button", "input", "select", "textarea"])
    func controlsDoNotInheritTextStyles(tag: String) throws {
        let css = """
            div { letter-spacing:3px; word-spacing:4px; text-transform:uppercase; text-indent:9px;
                text-shadow:1px 1px red; line-height:40px }
            """
        let control = try #require(boxes("<div><\(tag)>a b</\(tag)></div>", css: css)[tag])
        #expect(control.spacing == TextSpacing(letter: 0, word: 0))
        #expect(control["text-transform"] == "none" && control["text-shadow"] == "none")
        #expect(["0", "0px"].contains(control["text-indent"]))
        #expect(control.lineHeight < 20)
        let styled = try #require(
            boxes("<div><\(tag)>a b</\(tag)></div>", css: css + tag + " { letter-spacing:2px }")[tag]
        )
        #expect(styled.spacing.letter == 2)
    }

    @Test(arguments: [
        ("color: initial", SIMD4<Float>(0, 0, 0, 1)),
        ("all: initial", SIMD4<Float>(0, 0, 0, 1)),
        ("color: var(--absent, initial)", SIMD4<Float>(0, 0, 0, 1)),
        ("all: var(--absent, initial)", SIMD4<Float>(0, 0, 0, 1)),
        ("color: inherit", SIMD4<Float>(1, 0, 0, 1)),
        ("color: unset", SIMD4<Float>(1, 0, 0, 1)),
    ])
    func colorWideKeywordsResetOrInherit(declaration: String, expected: SIMD4<Float>) throws {
        let document = HTMLParser.parse(
            "<!doctype html><div><p style='\(declaration)'><span>x</span></p></div>"
        )
        let layout = LayoutEngine(
            document,
            css: "body { margin:0 } div { color:red } p { margin:0 }",
            viewport: CGSize(width: 200, height: 100),
            images: [:],
            fonts: [:]
        )
        var found: [String: Box] = [:]
        func visit(_ box: Box) {
            if found[box.node.tag] == nil { found[box.node.tag] = box }
            box.children.forEach(visit)
        }
        visit(layout.root)
        let paragraph = try #require(found["p"])
        let span = try #require(found["span"])
        #expect(paragraph.color == expected)
        #expect(span.color == expected)
        let paint = layout.paint(scroll: 0)
        let textColor = paint.displayList.commands.compactMap { command -> SIMD4<Float>? in
            if case .text("x", _, let color, _, _) = command { return color }
            return nil
        }.first
        #expect(textColor == expected)
    }
}
