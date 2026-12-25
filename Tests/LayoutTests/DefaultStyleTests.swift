import CSS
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

    @Test("HTML align, <center>, <font>, and -webkit-center align block children per HTML §15.3")
    func presentationalTextAndBlockAlignment() throws {
        let document = HTMLParser.parse(
            """
            <center><div id="cbox"></div><table id="ctbl"><tr><td>a</td></tr></table></center>
            <div align="center"><p id="dcenter"></p></div>
            <div align="center" style="text-align:left"><p id="override"></p></div>
            <div style="text-align:center"><p id="stdcenter"></p></div>
            <div style="text-align:-webkit-center"><p id="autoleft"></p></div>
            <p align="right" id="pright">x</p>
            <h1 align="center" id="hcenter">x</h1>
            <div id="wright" style="text-align:-webkit-right"><p id="rbox"></p></div>
            <font id="f1" size="5" color="#f00" face="monospace">a</font>
            <font id="f2" size="+2">b</font>
            <font id="f3" size="-1">c</font>
            <font id="f4" size="99">d</font>
            <font id="f5" size="0">e</font>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                body, p, h1 { margin:0 }
                #cbox, #dcenter, #override, #stdcenter, #autoleft, #rbox { width:100px; height:10px }
                #ctbl { width:100px; border-collapse:collapse }
                #autoleft { margin-left:0; margin-right:auto }
                """,
            viewport: CGSize(width: 400, height: 400)
        )
        func frame(_ id: String) throws -> CGRect {
            let node = try #require(document.descendants.first { $0["id"] == id })
            return try #require(result.frames[ObjectIdentifier(node)])
        }

        // <center>, <div align="center">, and <table width="100"> center inside 400px.
        #expect(try frame("cbox").minX == 150)
        #expect(try frame("ctbl").minX == 150)
        #expect(try frame("dcenter").minX == 150)
        // Author CSS text-align:left overrides presentational align="center".
        #expect(try frame("override").minX == 0)
        // Standard text-align:center does not center block boxes.
        #expect(try frame("stdcenter").minX == 0)
        // Auto margin overrides -webkit-center.
        #expect(try frame("autoleft").minX == 0)
        // -webkit-right shifts non-auto-margin block box to right edge.
        #expect(try frame("rbox").minX == 300)

        let fontBoxes = boxes(
            """
            <p align="right" id="pright">x</p>
            <h1 align="center" id="hcenter">x</h1>
            <font id="f1" size="5" color="#f00" face="monospace">a</font>
            <font id="f2" size="+2">b</font>
            <font id="f3" size="-1">c</font>
            <font id="f4" size="99">d</font>
            <font id="f5" size="0">e</font>
            """
        )
        #expect(fontBoxes["p"]?["text-align"] == "-webkit-right")
        #expect(fontBoxes["h1"]?["text-align"] == "-webkit-center")
        let fonts = document.descendants.filter { $0.tag == "font" }
        try #require(fonts.count == 5)
        let sheet = StyleSheet("", viewportWidth: 400)
        #expect(sheet.style(for: fonts[0])["font-size"] == "20px")
        #expect(sheet.style(for: fonts[0])["color"] == "rgb(255, 0, 0)")
        #expect(sheet.style(for: fonts[0])["font-family"] == "monospace")
        #expect(sheet.style(for: fonts[1])["font-size"] == "24px")
        #expect(sheet.style(for: fonts[2])["font-size"] == "13px")
        #expect(sheet.style(for: fonts[3])["font-size"] == "48px")
        #expect(sheet.style(for: fonts[4])["font-size"] == "10px")
    }

    @Test func textControlAppliesTextTransformIndentAndEllipsis() throws {
        func paintedTexts(
            _ html: String,
            css: String,
            focused: Bool = false
        ) -> [(text: String, x: Double, y: Double)] {
            let document = HTMLParser.parse("<!doctype html>" + html)
            if focused, let control = document.descendants.first(where: { $0.isTextEntryControl }) {
                control.userActionState.insert(.focus)
            }
            let result = LayoutEngine.render(
                document,
                css: "body { margin:0 } input, textarea { border:0; padding:0; font:16px/20px Menlo }" + css,
                viewport: CGSize(width: 200, height: 100)
            )
            return result.displayList.commands.compactMap { command in
                if case .text(let text, _, _, let origin, _) = command {
                    return (text, origin.x, origin.y)
                }
                return nil
            }
        }

        // text-transform on value, placeholder, password, and length-changing ß -> SS.
        let upper = paintedTexts(
            "<input value='hello'>",
            css: "input { text-transform: uppercase }"
        )
        #expect(upper.map(\.text).joined() == "HELLO")

        let placeholder = paintedTexts(
            "<input placeholder='enter name'>",
            css: "input { text-transform: capitalize }"
        )
        #expect(placeholder.map(\.text).joined() == "Enter Name")

        let password = paintedTexts(
            "<input type='password' value='secret'>",
            css: "input { text-transform: uppercase }"
        )
        #expect(password.map(\.text).joined() == "••••••")

        let sharpS = paintedTexts(
            "<input value='straße'>",
            css: "input { text-transform: uppercase }"
        )
        #expect(sharpS.map(\.text).joined() == "STRASSE")

        // text-indent on input and each-line textarea (with text-transform: lowercase).
        let unindented = try #require(paintedTexts("<input value='hi'>", css: "").first)
        let indented = try #require(
            paintedTexts("<input value='hi'>", css: "input { text-indent: 20px }").first
        )
        #expect(indented.x - unindented.x == 20)

        let area = paintedTexts(
            "<textarea>FIRST\nSECOND</textarea>",
            css:
                "textarea { width:160px; height:60px; text-transform: lowercase; text-indent: 16px each-line }"
        )
        #expect(area.map(\.text) == ["first", "second"])
        #expect(area.allSatisfy { $0.x == 16 })

        // text-overflow: ellipsis on unfocused input value, placeholder, and clipping textarea.
        let elidedValue = paintedTexts(
            "<input value='long overflow text value'>",
            css: "input { width:60px; text-overflow: ellipsis }"
        )
        #expect(elidedValue.contains { $0.text == "…" })

        let focusedValue = paintedTexts(
            "<input value='long overflow text value'>",
            css: "input { width:60px; text-overflow: ellipsis }",
            focused: true
        )
        #expect(!focusedValue.contains { $0.text == "…" })

        let elidedPlaceholder = paintedTexts(
            "<input placeholder='long overflow placeholder'>",
            css: "input { width:60px; text-overflow: ellipsis }"
        )
        #expect(elidedPlaceholder.contains { $0.text == "…" })

        let elidedArea = paintedTexts(
            "<textarea>long overflow textarea line</textarea>",
            css:
                "textarea { width:60px; height:30px; overflow: hidden; white-space: nowrap; text-overflow: ellipsis }"
        )
        #expect(elidedArea.contains { $0.text == "…" })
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
