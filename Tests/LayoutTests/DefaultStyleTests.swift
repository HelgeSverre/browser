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
}
