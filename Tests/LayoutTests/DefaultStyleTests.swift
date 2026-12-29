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

    @Test func tableBodyAndImagePresentationalAttributes() throws {
        let document = HTMLParser.parse(
            """
            <!doctype html>
            <body bgcolor="#eef" text="#123" marginwidth="12" marginheight="14">
              <table id="t0" border="0" cellpadding="0" bgcolor="#f6f6ef" width="0">
                <tr id="r0" bgcolor="#112233">
                  <td id="c0" bgcolor="#cc1010" align="right" nowrap>a</td>
                  <td id="c0b">
                    <table id="inner"><tr><td id="inner-cell">nested</td></tr></table>
                  </td>
                </tr>
              </table>
              <table id="t3" border="3" cellpadding="9" align="center" style="border-top-width:5px">
                <tr><td id="c3">b</td></tr>
              </table>
              <table id="te" border="" align="left"><tr><td id="ce">c</td></tr></table>
              <table id="tr" align="right"><tr><td>d</td></tr></table>
              <img id="i1" align="left" hspace="4" vspace="6" border="2">
              <img id="i2" align="absmiddle" border="0">
            </body>
            """
        )
        let layout = LayoutEngine(
            document,
            css: "",
            viewport: CGSize(width: 400, height: 300),
            images: [:],
            fonts: [:]
        )
        var byID: [String: Box] = [:]
        var bodyBox: Box?
        func visit(_ box: Box) {
            if box.node.tag == "body" { bodyBox = box }
            if let id = box.node["id"] { byID[id] = box }
            box.children.forEach(visit)
        }
        visit(layout.root)

        #expect(bodyBox?["background-color"] == "rgb(238, 238, 255)")
        #expect(bodyBox?["color"] == "rgb(17, 34, 51)")
        #expect(bodyBox?["margin-left"] == "12px")
        #expect(bodyBox?["margin-right"] == "12px")
        #expect(bodyBox?["margin-top"] == "14px")
        #expect(bodyBox?["margin-bottom"] == "14px")

        let t0 = try #require(byID["t0"])
        #expect(t0["background-color"] == "rgb(246, 246, 239)")
        #expect(t0["border-top-width"].isEmpty)
        #expect(t0["width"].isEmpty)
        #expect(byID["r0"]?["background-color"] == "rgb(17, 34, 51)")

        let c0 = try #require(byID["c0"])
        #expect(c0["background-color"] == "rgb(204, 16, 16)")
        #expect(c0["padding-top"] == "0px")
        #expect(c0["text-align"] == "-webkit-right")
        #expect(c0["text-wrap-mode"] == "nowrap")
        #expect(c0["border-top-width"].isEmpty)

        // Nested table does not inherit outer table's cellpadding or border.
        let innerCell = try #require(byID["inner-cell"])
        #expect(innerCell["padding-top"] == "1px")
        #expect(innerCell["border-top-width"].isEmpty)

        // Author CSS overrides presentational border width.
        let t3 = try #require(byID["t3"])
        #expect(t3["border-top-width"] == "5px")
        #expect(t3["border-left-width"] == "3px")
        #expect(t3["border-top-style"] == "outset")
        #expect(t3["margin-left"] == "auto" && t3["margin-right"] == "auto")

        let c3 = try #require(byID["c3"])
        #expect(c3["padding-top"] == "9px")
        #expect(c3["border-top-width"] == "1px")
        #expect(c3["border-top-style"] == "inset")

        let te = try #require(byID["te"])
        #expect(te["border-top-width"] == "1px")
        #expect(te["border-top-style"] == "outset")
        #expect(te["float"] == "left")
        #expect(byID["ce"]?["border-top-width"] == "1px")
        #expect(byID["ce"]?["border-top-style"] == "inset")
        #expect(byID["tr"]?["float"] == "right")

        let i1 = try #require(byID["i1"])
        #expect(i1["float"] == "left")
        #expect(i1["margin-left"] == "4px" && i1["margin-right"] == "4px")
        #expect(i1["margin-top"] == "6px" && i1["margin-bottom"] == "6px")
        #expect(i1["border-top-width"] == "2px" && i1["border-top-style"] == "solid")

        let i2 = try #require(byID["i2"])
        #expect(i2["vertical-align"] == "middle")
        #expect(i2["border-top-width"] == "0px")
        #expect(i2["border-top-style"].isEmpty)
    }

    @Test func tableFrameAndRulesPresentationalAttributes() throws {
        let frames: [(String, [String])] = [
            ("void", ["hidden", "hidden", "hidden", "hidden"]),
            ("above", ["solid", "hidden", "hidden", "hidden"]),
            ("below", ["hidden", "hidden", "solid", "hidden"]),
            ("hsides", ["solid", "hidden", "solid", "hidden"]),
            ("lhs", ["hidden", "hidden", "hidden", "solid"]),
            ("rhs", ["hidden", "solid", "hidden", "hidden"]),
            ("vsides", ["hidden", "solid", "hidden", "solid"]),
            ("box", ["solid", "solid", "solid", "solid"]),
            ("BORDER", ["solid", "solid", "solid", "solid"]),
        ]
        var html = "<!doctype html><body>"
        for (index, (value, _)) in frames.enumerated() {
            html += #"<table id="f\#(index)" frame="\#(value)"><tr><td>x</td></tr></table>"#
        }
        html += """
            <table id="finvalid" frame="bogus" border="2"><tr><td>x</td></tr></table>
            <table id="rnone" border="1" rules="NONE"><tr><td id="rnone-c">x</td></tr></table>
            <table id="rgroups" rules="Groups">
              <colgroup id="cg1"><col id="col-g"></colgroup>
              <thead id="thg"><tr><td id="thg-c">h</td></tr></thead>
              <tbody id="tbg"><tr><td id="tbg-c">b</td></tr></tbody>
            </table>
            <table id="rrows" border="1" frame="hsides" rules="rows">
              <tr id="rr-tr"><td id="rr-c">r</td></tr>
            </table>
            <table id="rcols" border="1" rules="cols">
              <colgroup><col id="rc-col"></colgroup>
              <tr><td id="rc-c">c</td></tr>
            </table>
            <table id="rall" rules="all"><tr><td id="ra-c">a</td></tr></table>
            <table id="rinvalid" border="1" rules="invalid"><tr><td id="ri-c">i</td></tr></table>
            </body>
            """
        let layout = LayoutEngine(
            HTMLParser.parse(html),
            css: "",
            viewport: CGSize(width: 400, height: 300),
            images: [:],
            fonts: [:]
        )
        var byID: [String: Box] = [:]
        func visit(_ box: Box) {
            if let id = box.node["id"] { byID[id] = box }
            box.children.forEach(visit)
        }
        visit(layout.root)

        let sides = ["top", "right", "bottom", "left"]
        for (index, (value, expected)) in frames.enumerated() {
            let table = try #require(byID["f\(index)"])
            let actual = sides.map { table["border-\($0)-style"] }
            #expect(actual == expected, "frame=\(value)")
        }

        // Invalid frame preserves border outset.
        let finvalid = try #require(byID["finvalid"])
        #expect(finvalid["border-top-style"] == "outset")
        #expect(finvalid["border-top-width"] == "2px")

        // rules="NONE" collapses table, hides outer edges, and removes cell inset borders.
        let rnone = try #require(byID["rnone"])
        #expect(rnone["border-collapse"] == "collapse")
        #expect(rnone["border-top-style"] == "hidden")
        #expect(try #require(byID["rnone-c"])["border-top-style"].isEmpty)

        // rules="Groups" applies vertical borders on colgroup and horizontal borders on thead/tbody.
        let rgroups = try #require(byID["rgroups"])
        #expect(rgroups["border-collapse"] == "collapse")
        #expect(rgroups["border-top-width"] == "1px")
        #expect(rgroups["border-top-style"] == "hidden")
        #expect(try #require(byID["cg1"])["border-left-style"] == "solid")
        #expect(try #require(byID["cg1"])["border-right-style"] == "solid")
        #expect(try #require(byID["thg"])["border-top-style"] == "solid")
        #expect(try #require(byID["thg"])["border-bottom-style"] == "solid")
        #expect(try #require(byID["tbg"])["border-top-style"] == "solid")
        #expect(try #require(byID["tbg"])["border-bottom-style"] == "solid")
        #expect(try #require(byID["thg-c"])["border-top-style"].isEmpty)

        // rules="rows" + frame="hsides": outer top/bottom solid, left/right hidden, tr top/bottom solid.
        let rrows = try #require(byID["rrows"])
        #expect(sides.map { rrows["border-\($0)-style"] } == ["solid", "hidden", "solid", "hidden"])
        #expect(try #require(byID["rr-tr"])["border-top-style"] == "solid")
        #expect(try #require(byID["rr-tr"])["border-bottom-style"] == "solid")
        #expect(try #require(byID["rr-c"])["border-left-style"].isEmpty)

        // rules="cols" sets left/right solid on col and cells without top/bottom cell borders.
        let rcCol = try #require(byID["rc-col"])
        let rcCell = try #require(byID["rc-c"])
        #expect(rcCol["border-left-style"] == "solid")
        #expect(rcCol["border-right-style"] == "solid")
        #expect(rcCell["border-left-style"] == "solid")
        #expect(rcCell["border-right-style"] == "solid")
        #expect(rcCell["border-top-style"].isEmpty)

        // rules="all" sets all four cell sides to 1px solid.
        let raCell = try #require(byID["ra-c"])
        #expect(
            sides.allSatisfy {
                raCell["border-\($0)-width"] == "1px" && raCell["border-\($0)-style"] == "solid"
            }
        )

        // Invalid rules falls back to border="1" defaults.
        let rinvalid = try #require(byID["rinvalid"])
        #expect(rinvalid["border-collapse"].isEmpty)
        #expect(rinvalid["border-top-style"] == "outset")
        #expect(try #require(byID["ri-c"])["border-top-style"] == "inset")
    }

    @Test func tableInheritanceResetsInQuirksAndStandardsModes() throws {
        func styles(doctype: String, containerStyle: String, tableStyle: String = "") -> (
            table: Box, cell: Box
        )? {
            let document = HTMLParser.parse(
                "\(doctype)<div style=\"\(containerStyle)\"><table id=\"t\" style=\"\(tableStyle)\"><tr><td id=\"d\">x</td></tr></table></div>"
            )
            let layout = LayoutEngine(
                document,
                css: "",
                viewport: CGSize(width: 400, height: 300),
                images: [:],
                fonts: [:]
            )
            var found: [String: Box] = [:]
            func visit(_ box: Box) {
                if let id = box.node["id"] { found[id] = box }
                box.children.forEach(visit)
            }
            visit(layout.root)
            guard let t = found["t"], let d = found["d"] else { return nil }
            return (t, d)
        }

        let inherited =
            "font-size:24px;font-weight:bold;font-style:italic;line-height:40px;white-space:nowrap;text-align:right"
        let quirks = try #require(styles(doctype: "", containerStyle: inherited))
        #expect(quirks.table.fontSize == 16)
        #expect(quirks.table["font-weight"] == "400" || quirks.table["font-weight"].isEmpty)
        #expect(quirks.table["font-style"].isEmpty || quirks.table["font-style"] == "normal")
        #expect(quirks.table["line-height"].isEmpty || quirks.table["line-height"] == "normal")
        #expect(quirks.table["text-wrap-mode"].isEmpty || quirks.table["text-wrap-mode"] == "wrap")
        #expect(quirks.table["text-align"].isEmpty || quirks.table["text-align"] == "start")
        #expect(quirks.cell.fontSize == 16)

        // Author CSS on a quirks-mode table overrides the UA reset.
        let quirksAuthor = try #require(
            styles(doctype: "", containerStyle: inherited, tableStyle: "font-size:12px;text-align:center")
        )
        #expect(quirksAuthor.table.fontSize == 12)
        #expect(quirksAuthor.table["text-align"] == "center")

        // Standards-mode tables keep inherited typography and normal text-align.
        let standards = try #require(styles(doctype: "<!doctype html>", containerStyle: inherited))
        #expect(standards.table.fontSize == 24)
        #expect(standards.table["font-weight"] == "700")
        #expect(standards.table["font-style"] == "italic")
        #expect(standards.table["text-wrap-mode"] == "nowrap")
        #expect(standards.table["text-align"] == "right")

        // Both modes reset inherited legacy -webkit-* alignment on table to start.
        let legacyCenter = try #require(
            styles(doctype: "<!doctype html>", containerStyle: "text-align:-webkit-center")
        )
        #expect(legacyCenter.table["text-align"] == "start")
        #expect(legacyCenter.cell["text-align"] == "start")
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

    @Test func fieldsetAndLegendDefaultStylesAndNotchedBorderGeometry() throws {
        let document = HTMLParser.parse(
            """
            <!doctype html>
            <body style="margin:0">
              <fieldset id="with"><legend id="leg">Title</legend><div id="body" style="height:20px"></div></fieldset>
              <fieldset id="plain"><div style="height:20px"></div></fieldset>
            </body>
            """
        )
        let layout = LayoutEngine(
            document,
            css: "",
            viewport: CGSize(width: 200, height: 160),
            images: [:],
            fonts: [:]
        )
        var found: [String: Box] = [:]
        func visit(_ box: Box) {
            if let id = box.node["id"] { found[id] = box }
            box.children.forEach(visit)
        }
        visit(layout.root)
        let fieldset = try #require(found["with"])
        let legend = try #require(found["leg"])
        let body = try #require(found["body"])
        let plain = try #require(found["plain"])

        // HTML §15.5.8 UA defaults: 2px groove border, 2px inline margin, 2px legend inline padding.
        #expect(fieldset["border-top-style"] == "groove")
        #expect(fieldset.border.top == 2)
        #expect(fieldset.border.left == 2)
        #expect(fieldset.margin.left == 2)
        #expect(fieldset.margin.right == 2)
        #expect(legend.display == "block")
        #expect(legend.padding.left == 2)
        #expect(legend.padding.right == 2)

        // Legend straddles the top border midline, and content sits below legend + padding-top.
        let legendLayout = try #require(fieldset.legendLayout)
        #expect(legendLayout.borderTopWidth == 2)
        #expect(legendLayout.borderTopInset > 0)
        #expect(abs(legendLayout.borderTopInset - (legend.frame.height - 2) / 2) < 0.01)
        #expect(legendLayout.notchMaxX > legendLayout.notchMinX)
        #expect(body.frame.minY >= legend.frame.height - fieldset.border.top - 0.01)

        // A fieldset without a rendered legend keeps an un-notched border.
        #expect(plain.legendLayout == nil)

        // Display list emits a clipOut notch for the fieldset with a rendered legend.
        let commands = layout.paint(scroll: 0).displayList.commands
        #expect(
            commands.contains {
                if case .clipOut(_, _) = $0 { return true }
                return false
            }
        )
    }

    @Test func formControlsAdaptToDarkColorSchemeAndKeepAuthorOverrides() throws {
        func findBoxes(_ html: String, css: String = "", prefersDark: Bool = false) -> [String: Box] {
            let document = HTMLParser.parse("<!doctype html>" + html)
            let viewport = CGSize(width: 400, height: 300)
            let sheet = LayoutEngine.styleSheet(css: css, scriptingEnabled: true, viewport: viewport)
            let layout = LayoutEngine(
                document,
                sheet: sheet.preferring(dark: prefersDark),
                viewport: viewport,
                images: [:],
                fontSources: [],
                scale: 1,
                scrollbarStyle: .overlay
            )
            var found: [String: Box] = [:]
            func visit(_ box: Box) {
                if let id = box.node["id"] { found[id] = box }
                box.children.forEach(visit)
            }
            visit(layout.root)
            return found
        }

        let html = """
            <div class="scheme">
              <input id="text" type="text" value="hi">
              <textarea id="area"></textarea>
              <input id="number" type="number">
              <button id="btn">Go</button>
              <select id="sel"><option>A</option></select>
              <input id="chk" type="checkbox">
              <input id="rng" type="range" value="50">
              <progress id="prog" value="0.5"></progress>
              <meter id="mtr" value="0.5"></meter>
              <input id="ovr" type="text" style="background-color: rgb(10, 20, 30); color: rgb(200, 100, 50)">
              <input id="chk-ovr" type="checkbox" checked style="accent-color: rgb(255, 0, 128)">
            </div>
            """
        let light = findBoxes(html, css: ".scheme { color-scheme: light }")
        let dark = findBoxes(html, css: ".scheme { color-scheme: dark }")

        for id in ["text", "sel", "area", "number"] {
            let day = try #require(light[id])
            let night = try #require(dark[id])
            #expect(day.backgroundColor == Color(repeating: 1))
            #expect(day.color == Color(0, 0, 0, 1))
            #expect(night.backgroundColor == Color(59.0 / 255, 59.0 / 255, 59.0 / 255, 1))
            #expect(night.color == Color(repeating: 1))
        }

        let lightBtn = try #require(light["btn"])
        let darkBtn = try #require(dark["btn"])
        #expect(lightBtn.backgroundColor == Color(239.0 / 255, 239.0 / 255, 239.0 / 255, 1))
        #expect(darkBtn.backgroundColor == Color(107.0 / 255, 107.0 / 255, 107.0 / 255, 1))
        #expect(darkBtn.color == Color(repeating: 1))

        // Author overrides win over dark UA defaults.
        let darkOverride = try #require(dark["ovr"])
        #expect(
            darkOverride.backgroundColor
                == Color(10.0 / 255, 20.0 / 255, 30.0 / 255, 1)
        )
        #expect(darkOverride.color == Color(200.0 / 255, 100.0 / 255, 50.0 / 255, 1))
        let darkChkOverride = try #require(dark["chk-ovr"])
        #expect(darkChkOverride.controlAccent == Color(1, 0, 128.0 / 255, 1))

        // Native widget paint surfaces (checkbox, range, progress, meter) turn dark under color-scheme: dark.
        let rect = CGRect(x: 0, y: 0, width: 100, height: 20)
        var checkLight: [DrawCommand] = []
        var checkDark: [DrawCommand] = []
        try #require(light["chk"]).paintCheckable(
            .checkbox,
            in: CGRect(x: 0, y: 0, width: 14, height: 14),
            commands: &checkLight
        )
        try #require(dark["chk"]).paintCheckable(
            .checkbox,
            in: CGRect(x: 0, y: 0, width: 14, height: 14),
            commands: &checkDark
        )
        let lightPaper = checkLight.compactMap { if case .fill(_, let c, _) = $0 { c } else { nil } }.first
        let darkPaper = checkDark.compactMap { if case .fill(_, let c, _) = $0 { c } else { nil } }.first
        #expect(try #require(lightPaper) == Color(repeating: 1))
        #expect(try #require(darkPaper).relativeLuminance < 0.1)

        for prefersDark in [false, true] {
            let paired = findBoxes(
                """
                <input type=checkbox id=a style="color:black">
                <input type=checkbox id=b style="color:white">
                """,
                css: "body { color-scheme: light dark }",
                prefersDark: prefersDark
            )
            for id in ["a", "b"] {
                var commands: [DrawCommand] = []
                try #require(paired[id]).paintCheckable(.checkbox, in: rect, commands: &commands)
                let paper = commands.compactMap { if case .fill(_, let c, _) = $0 { c } else { nil } }.first
                #expect(paper == (prefersDark ? darkPaper : lightPaper))
            }
        }

        var rangeDark: [DrawCommand] = []
        try #require(dark["rng"]).paintRange(in: rect, commands: &rangeDark)
        let darkRangeTrack = rangeDark.compactMap { if case .fill(_, let c, _) = $0 { c } else { nil } }.first
        #expect(try #require(darkRangeTrack).relativeLuminance < 0.15)

        var progDark: [DrawCommand] = []
        try #require(dark["prog"]).paintProgress(in: rect, commands: &progDark)
        let darkProgTrack = progDark.compactMap { if case .fill(_, let c, _) = $0 { c } else { nil } }.first
        #expect(try #require(darkProgTrack).relativeLuminance < 0.15)

        var meterDark: [DrawCommand] = []
        try #require(dark["mtr"]).paintMeter(in: rect, commands: &meterDark)
        let darkMeterTrack = meterDark.compactMap { if case .fill(_, let c, _) = $0 { c } else { nil } }.first
        #expect(try #require(darkMeterTrack).relativeLuminance < 0.15)

        // Select indicator updates its cached image when color changes between light and dark.
        let selectBox = try #require(dark["sel"])
        let selectControl = try #require(selectBox.select)
        let lightChevron = selectControl.indicatorCommand(in: rect, color: Color(0, 0, 0, 1), scale: 1)
        let darkChevron = selectControl.indicatorCommand(in: rect, color: Color(1, 1, 1, 1), scale: 1)
        if case .image(let lightImg, _, _) = lightChevron,
            case .image(let darkImg, _, _) = darkChevron
        {
            #expect(lightImg !== darkImg)
        } else {
            Issue.record("Expected indicator images for select control")
        }
    }

    @Test(
        "Color input paints native inset swatch with fallback, scheme border, disabled opacity, and appearance none"
    )
    func colorInputNativeSwatch() throws {
        func findBoxes(_ html: String, css: String = "") -> [String: Box] {
            let document = HTMLParser.parse("<!doctype html>" + html)
            let layout = LayoutEngine(
                document,
                css: css,
                viewport: CGSize(width: 400, height: 300),
                images: [:],
                fonts: [:]
            )
            var found: [String: Box] = [:]
            func visit(_ box: Box) {
                if let id = box.node["id"] { found[id] = box }
                box.children.forEach(visit)
            }
            visit(layout.root)
            return found
        }

        let html = """
            <input id="valid" type="color" value="#3366cc">
            <input id="invalid" type="color" value="not-a-color">
            <input id="short" type="color" value="#f00">
            <input id="dark" type="color" value="#112233" style="color-scheme: dark">
            <input id="disabled" type="color" value="#ff0000" disabled>
            <input id="none" type="color" value="#00ff00" style="appearance: none">
            """
        let boxes = findBoxes(html)
        let bounds = CGRect(x: 0, y: 0, width: 38, height: 19)

        func swatchColors(for id: String) throws -> (fill: Color, border: Color, rect: CGRect)? {
            let box = try #require(boxes[id])
            var commands: [DrawCommand] = []
            box.paintColorInput(in: bounds, commands: &commands)
            if commands.isEmpty { return nil }
            let fill = commands.compactMap {
                if case .fill(let r, let c, _) = $0 { return (r, c) }
                return nil
            }.first
            let border = commands.compactMap {
                if case .stroke(_, let c, _, _) = $0 { return c }
                return nil
            }.first
            return (try #require(fill).1, try #require(border), try #require(fill).0)
        }

        // Valid #rrggbb paints an inset swatch with exact RGB.
        let valid = try #require(try swatchColors(for: "valid"))
        #expect(valid.rect.minX > bounds.minX && valid.rect.maxX < bounds.maxX)
        #expect(valid.fill == Color(0x33 / 255.0, 0x66 / 255.0, 0xCC / 255.0, 1))
        #expect(valid.border.w == 1)

        // Invalid and shorthand values fall back to #000000 per HTML §4.10.5.1.14.
        let invalid = try #require(try swatchColors(for: "invalid"))
        #expect(invalid.fill == Color(0, 0, 0, 1))
        let short = try #require(try swatchColors(for: "short"))
        #expect(short.fill == Color(0, 0, 0, 1))

        // Direct parser helper also rejects malformed inputs and accepts uppercase hex.
        #expect(Box.parseSimpleColor("#AbCdEf") == Color(0xAB / 255.0, 0xCD / 255.0, 0xEF / 255.0, 1))
        #expect(Box.parseSimpleColor("red") == Color(0, 0, 0, 1))
        #expect(Box.parseSimpleColor("#12345g") == Color(0, 0, 0, 1))

        // Dark color-scheme uses a lighter border than light color-scheme.
        let dark = try #require(try swatchColors(for: "dark"))
        #expect(dark.border.relativeLuminance > valid.border.relativeLuminance)

        // Disabled input reduces swatch and border opacity.
        let disabled = try #require(try swatchColors(for: "disabled"))
        #expect(disabled.fill.x == 1 && disabled.fill.y == 0 && disabled.fill.z == 0)
        #expect(disabled.fill.w == 0.5)
        #expect(disabled.border.w == 0.5)

        // appearance: none skips painting the native swatch.
        #expect(try swatchColors(for: "none") == nil)
        #expect(try #require(boxes["none"]).usesNativeColor == false)
    }

    /// The colors that fill rectangles of a given width, as a painted meter shows its bar and value.
    private func meterFills(_ meter: String, css: String) -> [Color] {
        let layout = LayoutEngine(
            HTMLParser.parse("<!doctype html><meter id=m \(meter)></meter>"),
            css: "body { margin: 0 } meter { display: block; width: 100px; height: 20px; }" + css,
            viewport: CGSize(width: 400, height: 300),
            images: [:],
            fonts: [:]
        )
        return layout.paint(scroll: 0).displayList.commands.compactMap { command in
            if case .fill(_, let color, _) = command { color } else { nil }
        }
    }

    private static let silver = Color(0.75, 0.75, 0.75, 1)
    private static let mint = Color(0, 1, 128.0 / 255, 1)
    private static let gold = Color(1, 204.0 / 255, 0, 1)
    private static let rose = Color(1, 0, 128.0 / 255, 1)

    /// `optimum` between `low` and `high`: a value below `low` is suboptimal and, further out, even less good.
    @Test(
        "meter values are styled by the region of the value",
        arguments: [
            ("min=0 max=100 low=30 high=70 optimum=50 value=50", Self.mint),
            ("min=0 max=100 low=30 high=70 optimum=50 value=20", Self.gold),
            ("min=0 max=100 low=30 high=70 optimum=100 value=80", Self.mint),
            ("min=0 max=100 low=30 high=70 optimum=100 value=10", Self.rose),
        ]
    )
    func meterValueRegions(attributes: String, value: Color) {
        let css = """
            #m::-webkit-meter-bar { background: silver; }
            #m::-webkit-meter-optimum-value { background: rgb(0, 255, 128); }
            #m::-webkit-meter-suboptimum-value { background: rgb(255, 204, 0); }
            #m::-webkit-meter-even-less-good-value { background: rgb(255, 0, 128); }
            """
        let fills = meterFills(attributes, css: css)
        #expect(fills.contains { $0.isApproximately(Self.silver) })
        #expect(fills.contains { $0.isApproximately(value) })
        // Only the part for the region that the value is in is painted.
        let others = [Self.mint, Self.gold, Self.rose].filter { !$0.isApproximately(value) }
        for other in others { #expect(!fills.contains { $0.isApproximately(other) }) }
    }

    @Test("meter parts keep the native colors that no author rule replaces")
    func meterPartsKeepNativeColors() {
        let attributes = "min=0 max=100 low=30 high=70 optimum=50 value=50"
        let native = meterFills(attributes, css: "")
        let nativeValue = Color(0.18, 0.67, 0.30, 1)
        #expect(native.contains { $0.isApproximately(nativeValue) })
        // The value keeps its native color under an authored bar.
        let onlyBar = meterFills(attributes, css: "#m::-webkit-meter-bar { background: rgb(0, 255, 128); }")
        #expect(onlyBar.contains { $0.isApproximately(Self.mint) })
        #expect(onlyBar.contains { $0.isApproximately(nativeValue) })
        // A style for another region does not reach this one.
        let otherRegion = meterFills(
            attributes,
            css: "#m::-webkit-meter-suboptimum-value { background: rgb(255, 204, 0); }"
        )
        #expect(otherRegion == native)
    }

    @Test("meter pseudo-elements are valid selectors")
    func meterPseudoElementSelectors() {
        for name in ["bar", "optimum-value", "suboptimum-value", "even-less-good-value"] {
            #expect(StyleSheet.supports("selector(meter::-webkit-meter-\(name))"))
        }
    }
}

extension Color {
    fileprivate func isApproximately(_ other: Color, tolerance: Float = 0.01) -> Bool {
        abs(x - other.x) <= tolerance && abs(y - other.y) <= tolerance && abs(z - other.z) <= tolerance
            && abs(w - other.w) <= tolerance
    }
}
