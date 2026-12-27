import CoreGraphics
import DOM
import Graphics
import HTML
import Layout
import Testing

@Suite("CSS float and clearance layout")
struct FloatLayoutTests {
    @Test(arguments: [(0, 14), (2, 14), (0, 46)])
    func relativeChildMarginsCollapseWithClearedParent(border: Int, gap: Int) {
        let sample = fixture(
            [
                ("float", "float:left; width:7px; height:33px"),
                ("wrap", "clear:both; margin-top:8px; border-top:\(border)px solid"),
                ("inner", "position:relative; top:5px; height:17px; margin:\(gap)px 0 11px"),
            ],
            structure: [("float", []), ("wrap", ["inner"])],
            containerStyle: "display:flow-root"
        )
        let result = render(sample)
        let outer = frame(sample.container, result)
        let wrapper = frame(sample.nodes["wrap"]!, result)
        let inner = frame(sample.nodes["inner"]!, result)
        let inset = CGFloat(border == 0 ? 0 : border + gap)
        #expect(wrapper.minY - outer.minY == CGFloat(border == 0 ? max(33, gap) : 33))
        #expect(inner.minY - wrapper.minY == inset + 5)
        #expect(wrapper.height == inset + inner.height)
        #expect(outer.maxY == wrapper.maxY + 11)
    }

    @Test(arguments: [4, 24])
    func nestedLineMeasuresFloatsAfterMarginCollapse(gap: Int) throws {
        let sample = fixture(
            [
                ("float", "float:left;width:27px;height:20px"),
                ("wrap", "margin:0"),
                ("inner", "margin-top:\(gap)px"),
            ],
            structure: [("float", []), ("wrap", ["inner"])],
            containerStyle: "display:flow-root"
        )
        sample.nodes["inner"]!.append(Node(tag: "#text", data: "a"))
        let result = render(sample)
        let first = try #require(
            result.displayList.commands.compactMap { command -> CGPoint? in
                if case .text(_, _, _, let origin, _) = command { return origin }
                return nil
            }.first
        )
        #expect(first.x - frame(sample.container, result).minX == (gap < 20 ? 27 : 0))
    }

    @Test(arguments: ["block", "flow-root"])
    func nestedFloatsClearAtTheContainingFormattingContext(display: String) {
        let sample = fixture(
            [
                ("wrap", "display:\(display);padding:4px 11px 7px"),
                ("float", "float:right;width:26px;height:42px;margin-bottom:5px"),
                ("after", "clear:both;height:15px"),
            ],
            structure: [("wrap", ["float"]), ("after", [])]
        )
        let result = render(sample)
        let wrapper = frame(sample.nodes["wrap"]!, result)
        let floated = frame(sample.nodes["float"]!, result)
        let after = frame(sample.nodes["after"]!, result)
        #expect(wrapper.height == (display == "block" ? 11 : 58))
        #expect(after.minY == floated.maxY + (display == "block" ? 5 : 12))
    }

    @Test("auto margins divide free space after sizing", arguments: [125, 200, 325])
    func horizontalMargins(available: Int) throws {
        let fixture = fixture(
            [
                ("middle", "width:160px; margin:0 auto; height:10px"),
                ("end", "max-width:100px; margin-left:auto; margin-right:10px; height:10px"),
                ("start", "width:55px; margin-left:17px; margin-right:auto; height:10px"),
                ("grid", "display:table; width:70px; margin-inline:auto; height:2px"),
            ],
            containerStyle: "width:\(available)px"
        )
        let result = render(fixture)
        let container = frame(fixture.container, result)
        func offset(_ name: String) throws -> Double {
            frame(try #require(fixture.nodes[name]), result).minX - container.minX
        }
        #expect(try offset("middle") == max(0, (container.width - 160) / 2))
        #expect(try offset("end") == container.width - 110)
        #expect(try offset("start") == 17)
        #expect(try offset("grid") == (container.width - 70) / 2)
    }

    @Test("opposing floats occupy the same available line and clear both advances below the tallest")
    func opposingFloatsAndClearBoth() {
        let fixture = fixture([
            ("left", "float:left; width:40px; height:30px"),
            ("right", "float:right; width:50px; height:45px"),
            ("clear", "clear:both; height:10px"),
        ])
        let result = render(fixture)
        let container = frame(fixture.container, result)
        let left = frame(fixture.nodes["left"]!, result)
        let right = frame(fixture.nodes["right"]!, result)
        let clear = frame(fixture.nodes["clear"]!, result)

        #expect(left.minY == right.minY)
        #expect(left.minX == container.minX)
        #expect(right.maxX == container.maxX)
        #expect(clear.minY - container.minY == 45)
    }

    @Test("a normal block retains its border box and can paint behind a left float")
    func blockBehindLeftFloat() {
        let fixture = fixture([
            ("float", "float:left; width:60px; height:40px"),
            ("content", "height:12px"),
        ])
        let result = render(fixture)
        let container = frame(fixture.container, result)
        let floated = frame(fixture.nodes["float"]!, result)
        let content = frame(fixture.nodes["content"]!, result)

        #expect(content.minX == container.minX)
        #expect(content.width == container.width)
        #expect(content.minY == floated.minY)
    }

    @Test(
        "inline lines regain the full width after a float",
        arguments: [("left", 40), ("right", 40), ("left", 89)]
    )
    func inlineLinesFollowFloatEdges(side: String, width: Int) throws {
        let sample = fixture(
            [("float", "float:\(side);width:\(width)px;height:20px")],
            containerStyle: "width:100px;font:10px/10px Menlo"
        )
        sample.container.append(Node(tag: "#text", data: "aaa bbb ccc ddd eee fff ggg hhh"))
        let result = render(sample)
        let start = frame(sample.container, result).minX
        var origins: [String: CGPoint] = [:]
        for case .text(let text, _, _, let point, _) in result.displayList.commands { origins[text] = point }
        let first = try #require(origins["aaa"])
        let later = try #require(origins["eee"])
        let fits = width == 40
        #expect(first.x == start + (fits && side == "left" ? 40 : 0))
        #expect(later.x == start)
        #expect(later.y == origins["hhh"]?.y)
        #expect(later.y == first.y + (fits ? 20 : 10))
    }

    @Test(arguments: [("left", 47), ("right", 47), ("right", 48)])
    func floatAfterWrappedInline(side: String, width: Int) {
        let atomic = "display:inline-block; vertical-align:top; height:16px"
        let sample = fixture(
            [
                ("first", "\(atomic); width:80px"),
                ("wrap", "display:inline"),
                ("before", "\(atomic); width:53px"),
                ("float", "float:\(side); width:\(width)px; height:12px"),
                ("after", "\(atomic); width:10px"),
            ],
            structure: [("wrap", ["before", "float", "after"])],
            containerStyle: "width:100px; font:10px/16px Menlo"
        )
        let result = render(sample)
        let first = frame(sample.nodes["first"]!, result)
        let before = frame(sample.nodes["before"]!, result)
        let floated = frame(sample.nodes["float"]!, result)
        let after = frame(sample.nodes["after"]!, result)
        let fits = width == 47
        #expect(before.minY == first.maxY)
        #expect(before.minX == (side == "left" ? floated.maxX : first.minX))
        #expect(floated.minY == (fits ? before.minY : before.maxY))
        #expect(after.minY == (fits ? before.maxY : before.minY))
    }

    @Test("a preceding block end margin positions a negative-margin float without shifting a cleared sibling")
    func precedingMarginAndNegativeFloatMargin() {
        let fixture = fixture([
            ("before", "height:20px; margin-bottom:24px"),
            ("float", "float:left; width:80px; height:30px; margin-top:-10px"),
            ("after", "clear:both; height:12px"),
        ])
        let result = render(fixture)
        let container = frame(fixture.container, result)
        let before = frame(fixture.nodes["before"]!, result)
        let floated = frame(fixture.nodes["float"]!, result)
        let after = frame(fixture.nodes["after"]!, result)
        #expect(floated.minY - container.minY == before.maxY - container.minY + 24 - 10)
        #expect(after.minY == floated.maxY)
    }

    @Test("adjoining positive and negative vertical margins collapse to their signed extremes")
    func signedVerticalMarginCollapse() {
        let fixture = fixture([
            ("first", "height:20px; margin-bottom:20px"),
            ("second", "height:11px; margin-top:-5px"),
        ])
        let result = render(fixture)
        let first = frame(fixture.nodes["first"]!, result)
        let second = frame(fixture.nodes["second"]!, result)
        #expect(second.minY - first.minY == 35)
    }

    @Test("floats share pending margins without consuming them", arguments: [0, 14, 24])
    func consecutiveFloats(pending: Int) {
        let fixture = fixture(
            [
                ("before", "height:20px; margin-bottom:\(pending)px"),
                ("first", "float:left; width:40px; height:30px; margin-top:-10px"),
                ("second", "float:left; width:50px; height:22px; margin-top:-10px"),
                ("after", "height:20px; margin-top:8px"),
            ],
            containerStyle: "width:300px; display:flow-root"
        )
        let result = render(fixture)
        let before = frame(fixture.nodes["before"]!, result)
        let first = frame(fixture.nodes["first"]!, result)
        let second = frame(fixture.nodes["second"]!, result)
        let after = frame(fixture.nodes["after"]!, result)
        let floatTop = before.maxY + CGFloat(pending) - 10
        let followingTop = before.maxY + CGFloat(max(8, pending))
        #expect(first.minY == floatTop)
        #expect(second.minY == first.minY)
        #expect(second.minX == first.maxX)
        #expect(after.minY == followingTop)
    }

    @Test("zero-height siblings collapse positive and negative extrema together")
    func adjacentEmptyBlocks() {
        let fixture = fixture([
            ("before", "height:20px; margin-bottom:24px"),
            ("empty", "margin:10px 0 -5px; height:25%"),
            ("blank", "margin:-3px 0 9px"),
            ("after", "margin-top:17px; height:20px"),
        ])
        let result = render(fixture)
        let before = frame(fixture.nodes["before"]!, result)
        #expect(frame(fixture.nodes["after"]!, result).minY == before.maxY + 24 - 5)
    }

    @Test("an auto-height percentage empty block stays empty and clearance uses the float edge")
    func emptyPercentageHeightAndClearance() {
        let fixture = fixture([
            ("float", "float:left; width:80px; height:30px"),
            ("empty", "height:25%; margin:18px 0"),
            ("after", "clear:both; height:8px"),
        ])
        let result = render(fixture)
        let container = frame(fixture.container, result)
        let floated = frame(fixture.nodes["float"]!, result)
        let empty = frame(fixture.nodes["empty"]!, result)
        let after = frame(fixture.nodes["after"]!, result)
        #expect(empty.height == 0)
        #expect(after.minY - container.minY == floated.maxY - container.minY)
    }

    @Test(
        "automatic-width floats use the shrink-to-fit width of their contents",
        arguments: ["display:block", "display:inline;float:right"]
    )
    func autoWidthFloat(childStyle: String) {
        let fixture = fixture(
            [
                ("float", "float:left"),
                ("inner", "\(childStyle); width:70px; height:8px"),
            ],
            structure: [("float", ["inner"])]
        )
        let result = render(fixture)
        #expect(frame(fixture.nodes["float"]!, result).width == 70)
    }

    @Test(arguments: ["block", "inline-flex"])
    func percentageChildContributesContentToAutoWidthFloat(display: String) {
        let sample = fixture(
            [
                ("float", "float:right; display:\(display)"),
                ("inner", "width:100%; max-width:80px"),
            ],
            structure: [("float", ["inner"])]
        )
        let leaf = Node(tag: "div", attributes: ["style": "width:29px; height:10px"])
        sample.nodes["inner"]!.append(leaf)
        let result = render(sample)
        #expect(frame(sample.nodes["float"]!, result).width == 29)
        #expect(frame(sample.nodes["inner"]!, result).width == 29)
    }

    @Test(
        "an inline-level floated element is blockified while a following block retains its containing width"
    )
    func inlineFloatBlockification() {
        let document = Node(tag: "#document")
        let body = Node(tag: "body")
        let container = Node(tag: "div", attributes: ["id": "container"])
        let floated = Node(tag: "span", attributes: ["id": "floated"])
        let following = Node(tag: "div", attributes: ["id": "following"])
        document.append(body)
        body.append(container)
        container.append(floated)
        container.append(following)
        let css = """
            #container { width: 120px }
            #floated { display:inline; float:left; width:30px; height:20px }
            #following { height:10px }
            """
        let result = LayoutEngine.render(document, css: css, viewport: CGSize(width: 300, height: 100))
        let containerFrame = frame(container, result)
        let floatFrame = frame(floated, result)
        let followingFrame = frame(following, result)
        #expect(floatFrame.width == 30)
        #expect(followingFrame.minX == containerFrame.minX)
        #expect(followingFrame.width == containerFrame.width)
    }

    @Test("clear applies to the selected side only")
    func directionalClearance() {
        let fixture = fixture([
            ("left", "float:left; width:20px; height:30px"),
            ("right", "float:right; width:20px; height:50px"),
            ("afterLeft", "clear:left; height:5px"),
            ("afterRight", "clear:right; height:5px"),
        ])
        let result = render(fixture)
        let container = frame(fixture.container, result)
        let afterLeft = frame(fixture.nodes["afterLeft"]!, result)
        let afterRight = frame(fixture.nodes["afterRight"]!, result)
        #expect(afterLeft.minY - container.minY == 30)
        #expect(afterRight.minY - container.minY == 50)
    }

    @Test(arguments: [
        ("<br clear='left'>", 40.0),
        ("<br clear='right'>", 80.0),
        ("<br clear='all'>", 80.0),
        ("<br CLEAR='ALL'>", 80.0),
        ("<br style='clear: left'>", 40.0),
        ("<br style='clear: right'>", 80.0),
        ("<br style='clear: both'>", 80.0),
        ("<br clear='all' style='clear: none'>", 20.0),
    ])
    func brClearAttributeAndCSSClearMoveFollowingContentBelowFloats(
        breakMarkup: String,
        expectedTop: Double
    ) throws {
        let document = HTMLParser.parse(
            """
            <!doctype html>
            <div class='box'>
              <div class='l'></div>
              <div class='r'></div>
              a\(breakMarkup)<span class='mark'></span>
            </div>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin: 0 }
                .box { width: 200px; font: 16px/20px Menlo }
                .l { float: left; width: 40px; height: 40px }
                .r { float: right; width: 40px; height: 80px }
                .mark { display: inline-block; width: 10px; height: 10px; background: #ff0000 }
                """,
            viewport: CGSize(width: 200, height: 160)
        )
        let mark = try #require(
            result.displayList.commands.compactMap { command -> CGRect? in
                if case .fill(let rect, Color(1, 0, 0, 1), _) = command { return rect }
                return nil
            }.first
        )
        // Line height is 20px, inline-block mark (10px tall) sits bottom-aligned inside line 2.
        #expect(mark.minY >= expectedTop && mark.minY < expectedTop + 20)
    }

    @Test("a block formatting context containing only floats has the float bottom as its content height")
    func floatContainment() {
        let fixture = fixture(
            [
                ("left", "float:left; width:30px; height:35px"),
                ("right", "float:right; width:30px; height:20px"),
            ],
            containerStyle: "width:200px; overflow:hidden"
        )
        let result = render(fixture)
        let container = frame(fixture.container, result)
        let left = frame(fixture.nodes["left"]!, result)
        #expect(container.height == left.height)
    }

    @Test(
        "shrink-to-fit and max-content containers sum consecutive floats without inserting whitespace",
        arguments: [
            ("position:absolute", "left", "left", "left"),
            ("float:left", "left", "right", "left"),
            ("display:inline-block", "right", "right", "right"),
            ("width:max-content", "left", "left", "right"),
        ]
    )
    func consecutiveFloatsSumInPreferredWidth(
        containerStyle: String,
        firstSide: String,
        secondSide: String,
        thirdSide: String
    ) {
        let sample = fixture(
            [
                ("first", "float:\(firstSide); width:36px; height:18px; margin-right:4px"),
                ("second", "float:\(secondSide); width:45px; height:18px"),
                ("third", "float:\(thirdSide); width:25px; height:18px"),
            ],
            containerStyle: containerStyle
        )
        // Interleave collapsible HTML whitespace between floated block siblings.
        sample.container.children.removeAll()
        for child in [
            Node(tag: "#text", data: "\n  "),
            sample.nodes["first"]!,
            Node(tag: "#text", data: "\n  "),
            sample.nodes["second"]!,
            Node(tag: "#text", data: "\n  "),
            sample.nodes["third"]!,
            Node(tag: "#text", data: "\n"),
        ] {
            sample.container.append(child)
        }
        let result = render(sample)
        let container = frame(sample.container, result)
        let first = frame(sample.nodes["first"]!, result)
        let second = frame(sample.nodes["second"]!, result)
        let third = frame(sample.nodes["third"]!, result)
        #expect(container.width == 110)
        #expect(first.minY == second.minY)
        #expect(second.minY == third.minY)
    }

    @Test(
        "clear breaks the preferred float line only when matching an active float side",
        arguments: [
            ("left", "left", "left", 55, false),
            ("right", "right", "right", 55, false),
            ("left", "right", "both", 55, false),
            ("left", "left", "right", 95, true),
        ]
    )
    func clearBreaksPreferredFloatLine(
        firstSide: String,
        secondSide: String,
        clear: String,
        expectedWidth: Int,
        sameRow: Bool
    ) {
        let sample = fixture(
            [
                ("first", "float:\(firstSide); width:40px; height:20px"),
                ("second", "float:\(secondSide); clear:\(clear); width:55px; height:20px"),
            ],
            containerStyle: "position:absolute"
        )
        let result = render(sample)
        let container = frame(sample.container, result)
        let first = frame(sample.nodes["first"]!, result)
        let second = frame(sample.nodes["second"]!, result)
        #expect(container.width == CGFloat(expectedWidth))
        #expect((first.minY == second.minY) == sameRow)
    }

    @Test(
        "min-content allows consecutive floats to wrap even under nowrap",
        arguments: [
            ("normal", 50, 60),
            ("nowrap", 50, 60),
            ("nowrap", 80, 80),
            ("nowrap", 200, 100),
        ]
    )
    func minContentWrapsFloatsInNarrowContainers(whiteSpace: String, available: Int, expected: Int) {
        let sample = fixture(
            [
                ("box", "float:left; white-space:\(whiteSpace)"),
                ("first", "float:left; width:40px; height:16px"),
                ("second", "float:left; width:60px; height:16px"),
            ],
            structure: [("box", ["first", "second"])],
            containerStyle: "width:\(available)px"
        )
        let result = render(sample)
        #expect(frame(sample.nodes["box"]!, result).width == CGFloat(expected))
    }

    @Test("preferred width adds floats beside inline text while preserving inter-word spaces")
    func floatWithInlineTextPreferredWidth() {
        let withFloat = fixture(
            [("float", "float:left; width:35px; height:14px")],
            containerStyle: "display:inline-block; font:12px/16px Menlo"
        )
        withFloat.container.children.removeAll()
        for child in [
            Node(tag: "#text", data: "alpha "),
            withFloat.nodes["float"]!,
            Node(tag: "#text", data: " beta"),
        ] {
            withFloat.container.append(child)
        }
        let textOnly = fixture([], containerStyle: "display:inline-block; font:12px/16px Menlo")
        textOnly.container.append(Node(tag: "#text", data: "alpha "))
        textOnly.container.append(Node(tag: "#text", data: " beta"))

        let withFloatResult = render(withFloat)
        let textOnlyResult = render(textOnly)
        let floatBox = frame(withFloat.container, withFloatResult)
        let textBox = frame(textOnly.container, textOnlyResult)
        #expect(floatBox.width == textBox.width + 35)
    }

    @Test(
        "a formatting context sits beside a float, or below it when it does not fit",
        arguments: [
            ("overflow:hidden", 40, 0, 160), ("display:flow-root", 40, 0, 160),
            ("display:flex", 40, 0, 160), ("display:grid", 40, 0, 160),
            ("contain:layout", 40, 0, 160), ("display:table; width:70px", 40, 0, 70),
            ("display:block", 0, 0, 200), ("overflow:hidden; width:180px", 0, 30, 180),
            ("overflow:hidden; min-width:180px", 0, 30, 200),
            ("overflow:hidden; margin-left:60px", 60, 0, 140),
            ("overflow:hidden; margin-left:10px", 40, 0, 160),
            ("overflow:hidden; width:60px; margin:0 auto", 90, 0, 60),
            ("overflow:hidden; clear:left", 0, 30, 200),
            // Margins do not take part in whether the border box fits.
            ("overflow:hidden; margin-right:20px; width:155px", 40, 0, 155),
            ("overflow:hidden; margin:0 -10px", 40, 0, 160),
            ("overflow:hidden; margin:0 -10px; width:165px", -10, 30, 165),
            ("overflow:hidden; width:80%", 40, 0, 160),
        ]
    )
    func formattingContextBesideFloat(style: String, x: Int, y: Int, width: Int) {
        let sample = fixture(
            [("float", "float:left; width:40px; height:30px"), ("box", "height:10px; \(style)")],
            containerStyle: "width:200px; display:flow-root"
        )
        let result = render(sample)
        let container = frame(sample.container, result)
        let box = frame(sample.nodes["box"]!, result)
        #expect(
            box.offsetBy(dx: -container.minX, dy: -container.minY)
                == CGRect(x: x, y: y, width: width, height: 10)
        )
    }

    @Test(
        "negative margins widen a formatting context below a float that leaves no space",
        arguments: [("0 -10px", -10, 220), ("0 0 0 -10px", -10, 210), ("0 -10px 0 0", 0, 210)]
    )
    func negativeMarginsBelowFloat(margin: String, x: Int, width: Int) {
        let sample = fixture(
            [
                ("float", "float:left; width:100%; height:30px"),
                ("box", "display:flex; height:10px; margin:\(margin)"),
            ],
            containerStyle: "width:200px; display:flow-root"
        )
        let result = render(sample)
        let container = frame(sample.container, result)
        #expect(
            frame(sample.nodes["box"]!, result).offsetBy(dx: -container.minX, dy: -container.minY)
                == CGRect(x: x, y: 30, width: width, height: 10)
        )
    }

    @Test(
        "an automatic table wraps to fit beside a float, down to its narrowest content",
        arguments: [(40, 40, 0, 160), (130, 130, 0, 70), (150, 0, 30, 180)]
    )
    func automaticTableBesideFloat(float: Int, x: Int, y: Int, width: Int) throws {
        let document = HTMLParser.parse(
            """
            <section><div></div><table><td><b></b><b></b><b></b></td></table></section>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:0 }
                section { width:200px; display:flow-root }
                div { float:left; width:\(float)px; height:30px }
                table { border-spacing:0 } td { padding:0 }
                b { display:inline-block; width:60px; height:10px }
                """,
            viewport: CGSize(width: 500, height: 200)
        )
        let table = try #require(document.descendants.first { $0.tag == "table" })
        let box = frame(table, result)
        #expect(box.origin == CGPoint(x: x, y: y))
        #expect(box.width == CGFloat(width))
    }

    @Test(
        "nested formatting contexts beside floats of two widths take polynomial time",
        .timeLimit(.minutes(1))
    )
    @MainActor func nestedFormattingContextsBesideFloats() throws {
        // The box starts beside the narrow float but reaches the wide one below it, so each level
        // has to be measured at two widths. Paint needs the stack of the main thread.
        let depth = 24
        let open = "<i></i><u></u><div>"
        let document = HTMLParser.parse(
            String(repeating: open, count: depth) + "<b></b>" + String(repeating: "</div>", count: depth)
        )
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:0 }
                i { float:left; width:3px; height:9px }
                u { float:left; clear:left; width:5px; height:900px }
                div { overflow:hidden }
                b { display:block; height:10px }
                """,
            viewport: CGSize(width: 500, height: 200)
        )
        let inner = try #require(document.descendants.first { $0.tag == "b" })
        #expect(frame(inner, result).minX == CGFloat(5 * depth))
        #expect(frame(inner, result).width == CGFloat(500 - 5 * depth))
    }

    @Test(
        "a formatting context clears every float beside its whole height",
        arguments: [
            ("height:20px", 40, 0, 160), ("height:50px", 80, 0, 120),
            ("height:50px; width:150px", 0, 60, 150),
        ]
    )
    func tallFormattingContextBesideFloats(style: String, x: Int, y: Int, width: Int) {
        let sample = fixture(
            [
                ("first", "float:left; width:40px; height:30px"),
                ("second", "float:left; clear:left; width:80px; height:30px"),
                ("box", "overflow:hidden; \(style)"),
            ],
            containerStyle: "width:200px; display:flow-root"
        )
        let result = render(sample)
        let container = frame(sample.container, result)
        let box = frame(sample.nodes["box"]!, result)
        #expect(box.minX - container.minX == CGFloat(x))
        #expect(box.minY - container.minY == CGFloat(y))
        #expect(box.width == CGFloat(width))
    }

    @Test(
        "preferred width adds a formatting context to the float beside it",
        arguments: [(0, 94), (30, 94), (50, 104)]
    )
    func formattingContextPreferredWidth(margin: Int, expected: Int) {
        let sample = fixture(
            [
                ("outer", "float:left"),
                ("float", "float:left; width:40px; height:30px"),
                ("box", "overflow:hidden; margin-left:\(margin)px"),
                ("content", "width:54px; height:10px"),
            ],
            structure: [("box", ["content"]), ("outer", ["float", "box"])]
        )
        let result = render(sample)
        #expect(frame(sample.nodes["outer"]!, result).width == CGFloat(expected))
    }

    @Test(
        "the margins of an empty formatting context do not collapse",
        arguments: [("visible", 9), ("hidden", 16)]
    )
    func emptyFormattingContextMargins(overflow: String, expected: Int) {
        let sample = fixture([
            ("first", "height:10px"),
            ("empty", "margin:7px 0 9px; overflow:\(overflow)"),
            ("last", "height:10px"),
        ])
        let result = render(sample)
        let gap = frame(sample.nodes["last"]!, result).minY - frame(sample.nodes["first"]!, result).maxY
        #expect(gap == CGFloat(expected))
    }

    @Test("a later float never starts above an earlier one", arguments: [("left", 120), ("right", 170)])
    func laterFloatStaysBelowEarlierFloats(side: String, x: Int) {
        let sample = fixture(
            [
                ("first", "float:left; width:120px; height:20px"),
                ("second", "float:left; width:120px; height:20px"),
                ("third", "float:\(side); width:30px; height:20px"),
            ],
            containerStyle: "width:200px; display:flow-root"
        )
        let result = render(sample)
        let container = frame(sample.container, result)
        let third = frame(sample.nodes["third"]!, result)
        #expect(third.minY == frame(sample.nodes["second"]!, result).minY)
        #expect(third.minY - container.minY == 20)
        #expect(third.minX - container.minX == CGFloat(x))
    }

    @Test("RTL maps logical float/clear and aligns overconstrained blocks and fieldset legends to the right")
    func rtlLogicalFloatClearAndBlockAlignment() throws {
        // 1. float: inline-start/inline-end and clear: inline-start/inline-end in RTL.
        let sample = fixture(
            [
                ("startFloat", "float:inline-start; width:40px; height:30px"),
                ("endFloat", "float:inline-end; width:30px; height:50px"),
                ("clearStart", "clear:inline-start; width:60px; height:10px"),
                ("clearEnd", "clear:inline-end; width:60px; height:10px"),
            ],
            containerStyle: "width:200px; direction:rtl"
        )
        let result = render(sample)
        let container = frame(sample.container, result)
        let startFloat = frame(sample.nodes["startFloat"]!, result)
        let endFloat = frame(sample.nodes["endFloat"]!, result)
        let clearStart = frame(sample.nodes["clearStart"]!, result)
        let clearEnd = frame(sample.nodes["clearEnd"]!, result)
        // inline-start floats to the right edge (x = 160), inline-end floats to the left edge (x = 0).
        #expect(startFloat.minX - container.minX == 160)
        #expect(endFloat.minX - container.minX == 0)
        // clear: inline-start clears the right (30px) float; clear: inline-end clears the left (50px) float.
        #expect(clearStart.minY - container.minY == 30)
        #expect(clearEnd.minY - container.minY == 50)
        // Overconstrained non-auto blocks align to the right edge (200 - 60 = 140).
        #expect(clearStart.minX - container.minX == 140)
        #expect(clearEnd.minX - container.minX == 140)

        // 2. <br style="clear: inline-start / inline-end"> in RTL clears the right / left float.
        func brMarkY(clear: String) throws -> CGFloat {
            let doc = HTMLParser.parse(
                """
                <!doctype html>
                <div class='box'>
                  <div class='s'></div>
                  <div class='e'></div>
                  a<br style='clear: \(clear)'><span class='mark'></span>
                </div>
                """
            )
            let res = LayoutEngine.render(
                doc,
                css: """
                    body { margin: 0 }
                    .box { width: 200px; direction: rtl; font: 16px/20px Menlo }
                    .s { float: inline-start; width: 40px; height: 40px }
                    .e { float: inline-end; width: 40px; height: 80px }
                    .mark { display: inline-block; width: 10px; height: 10px; background: #ff0000 }
                    """,
                viewport: CGSize(width: 200, height: 160)
            )
            let mark = try #require(
                res.displayList.commands.compactMap { command -> CGRect? in
                    if case .fill(let rect, Color(1, 0, 0, 1), _) = command { return rect }
                    return nil
                }.first
            )
            return mark.minY
        }
        let yStart = try brMarkY(clear: "inline-start")
        let yEnd = try brMarkY(clear: "inline-end")
        #expect(yStart >= 40 && yStart < 60)
        #expect(yEnd >= 80 && yEnd < 100)

        // 3. Overconstrained non-auto blocks ignore margin-left in RTL (including overflowing blocks),
        // while auto margins still center, and BFCs beside floats right-align inside the remaining span.
        let blocks = fixture(
            [
                ("over", "width:80px; height:10px; margin:0 20px 0 10px"),
                ("overflow", "width:240px; height:10px; margin:0 10px 0 5px"),
                ("centered", "width:80px; height:10px; margin:0 auto"),
                ("rFloat", "float:inline-start; width:50px; height:30px"),
                ("bfc", "display:flow-root; width:80px; height:20px; margin:0 10px 0 0"),
            ],
            containerStyle: "width:200px; direction:rtl"
        )
        let blockResult = render(blocks)
        let bBox = frame(blocks.container, blockResult)
        #expect(frame(blocks.nodes["over"]!, blockResult).minX - bBox.minX == 100)
        #expect(frame(blocks.nodes["overflow"]!, blockResult).minX - bBox.minX == -50)
        #expect(frame(blocks.nodes["centered"]!, blockResult).minX - bBox.minX == 60)
        // Right float occupies [150..200]; BFC (80px) right-aligns against span.right = 150 -> x = 70.
        #expect(frame(blocks.nodes["bfc"]!, blockResult).minX - bBox.minX == 70)

        // 4. <fieldset> in RTL aligns its <legend> to the right edge.
        let fsDoc = HTMLParser.parse(
            "<fieldset id='fs'><legend id='lg'>Title</legend></fieldset>"
        )
        let fsResult = LayoutEngine.render(
            fsDoc,
            css: """
                body { margin: 0 }
                #fs { direction: rtl; width: 200px; padding: 0; border: 2px solid black; margin: 0 }
                #lg { width: 60px; height: 20px; padding: 0; margin: 0 10px 0 0 }
                """,
            viewport: CGSize(width: 300, height: 100)
        )
        let fsNode = try #require(fsDoc.descendants.first { $0["id"] == "fs" })
        let lgNode = try #require(fsDoc.descendants.first { $0["id"] == "lg" })
        let fsFrame = frame(fsNode, fsResult)
        let lgFrame = frame(lgNode, fsResult)
        // Content width 200, border-left 2: legend sits 10px from right content edge -> x = 2 + 200 - 60 - 10 = 132.
        #expect(lgFrame.minX - fsFrame.minX == 132)
    }

    private func render(_ fixture: Fixture) -> LayoutResult {
        LayoutEngine.render(fixture.document, css: fixture.css, viewport: CGSize(width: 500, height: 200))
    }

    private func fixture(
        _ styles: [(String, String)],
        structure: [(String, [String])] = [],
        containerStyle: String = "width:200px"
    ) -> Fixture {
        let document = Node(tag: "#document")
        let body = Node(tag: "body")
        let container = Node(tag: "div", attributes: ["id": "container"])
        document.append(body)
        body.append(container)

        var nodes: [String: Node] = [:]
        for (name, _) in styles { nodes[name] = Node(tag: "div", attributes: ["id": name]) }
        let nested = Set(structure.flatMap(\.1))
        for (name, _) in styles where !nested.contains(name) && !structure.contains(where: { $0.0 == name }) {
            container.append(nodes[name]!)
        }
        for (parent, children) in structure {
            container.append(nodes[parent]!)
            for child in children { nodes[parent]!.append(nodes[child]!) }
        }
        let rules = ["#container { \(containerStyle) }"] + styles.map { "#\($0.0) { \($0.1) }" }
        return Fixture(
            document: document,
            container: container,
            nodes: nodes,
            css: rules.joined(separator: "\n")
        )
    }

    private func frame(_ node: Node, _ result: LayoutResult) -> CGRect {
        result.frames[ObjectIdentifier(node)]!
    }

    private struct Fixture {
        let document: Node
        let container: Node
        let nodes: [String: Node]
        let css: String
    }
}
