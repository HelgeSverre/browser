import CoreGraphics
import DOM
import Graphics
import HTML
import Testing

@testable import CSS
@testable import Layout

struct FlexTests {
    @Test("flex-grow divides positive free space by flex factors")
    func grow() {
        let fixture = flexFixture(
            container: "display:flex; width:300px",
            items: ["flex-grow:1; flex-basis:0px", "flex-grow:2; flex-basis:0px"]
        )
        let result = LayoutEngine.render(
            fixture.document,
            css: fixture.css,
            viewport: CGSize(width: 500, height: 200)
        )
        #expect(width(of: fixture.items[0], in: result) == 100)
        #expect(width(of: fixture.items[1], in: result) == 200)
    }

    @Test("the flex shorthand supports the common flex: 1 form")
    func shorthandOne() {
        let fixture = flexFixture(
            container: "display:flex; width:300px",
            items: ["flex:1", "flex:2"]
        )
        let result = LayoutEngine.render(
            fixture.document,
            css: fixture.css,
            viewport: CGSize(width: 500, height: 200)
        )
        #expect(width(of: fixture.items[0], in: result) == 100)
        #expect(width(of: fixture.items[1], in: result) == 200)
    }

    @Test("flex-shrink scales by the inner basis", arguments: [0, 20])
    func shrink(padding: Int) {
        let basis = "flex-basis:100px; flex-shrink:1"
        let fixture = flexFixture(
            container: "display:flex; width:150px",
            items: [basis + "; padding-left:\(padding)px", basis]
        )
        let result = LayoutEngine.render(
            fixture.document,
            css: fixture.css,
            viewport: CGSize(width: 500, height: 200)
        )
        let content = (150 - CGFloat(padding)) / 2
        #expect(width(of: fixture.items[0], in: result) == content + CGFloat(padding))
        #expect(width(of: fixture.items[1], in: result) == content)
    }

    @Test("A definite flex basis uses box sizing on the main axis", arguments: ["row", "column"])
    func basisBoxSizing(direction: String) {
        let style = "flex:0 0 40px; padding:3px 5px; border:1px solid"
        let fixture = flexFixture(
            container: "display:flex; flex-direction:\(direction); width:max-content",
            items: [style, style + "; box-sizing:border-box"]
        )
        let result = LayoutEngine.render(
            fixture.document,
            css: fixture.css,
            viewport: CGSize(width: 300, height: 200)
        )
        let axis: KeyPath<CGRect, CGFloat> = direction == "row" ? \.width : \.height
        let contentBox = frame(of: fixture.items[0], in: result)[keyPath: axis]
        let borderBox = frame(of: fixture.items[1], in: result)[keyPath: axis]
        #expect(contentBox == (direction == "row" ? 52 : 48))
        #expect(borderBox == 40)
        #expect(frame(of: fixture.container, in: result)[keyPath: axis] == contentBox + borderBox)
    }

    @Test("a max main size freezes a growing item before redistribution")
    func freezeAtMaximum() {
        let fixture = flexFixture(
            container: "display:flex; width:300px",
            items: ["flex-grow:1; flex-basis:0px; max-width:50px", "flex-grow:1; flex-basis:0px"]
        )
        let result = LayoutEngine.render(
            fixture.document,
            css: fixture.css,
            viewport: CGSize(width: 500, height: 200)
        )
        #expect(width(of: fixture.items[0], in: result) == 50)
        #expect(width(of: fixture.items[1], in: result) == 250)
    }

    @Test("gap contributes to placement but not flexible item size")
    func gap() {
        let fixture = flexFixture(
            container: "display:flex; width:300px; column-gap:20px",
            items: ["flex-grow:1; flex-basis:0px", "flex-grow:1; flex-basis:0px"]
        )
        let result = LayoutEngine.render(
            fixture.document,
            css: fixture.css,
            viewport: CGSize(width: 500, height: 200)
        )
        let left = frame(of: fixture.items[0], in: result)
        let right = frame(of: fixture.items[1], in: result)
        #expect(left.width == 140)
        #expect(right.width == 140)
        #expect(right.minX - left.maxX == 20)
    }

    @Test("wrapping creates a second flex line")
    func wrap() {
        let fixture = flexFixture(
            container: "display:flex; width:150px; flex-wrap:wrap; row-gap:10px",
            items: [
                "flex-basis:70px; height:20px", "flex-basis:70px; height:20px",
                "flex-basis:70px; height:20px",
            ]
        )
        let result = LayoutEngine.render(
            fixture.document,
            css: fixture.css,
            viewport: CGSize(width: 500, height: 200)
        )
        let first = frame(of: fixture.items[0], in: result)
        let second = frame(of: fixture.items[1], in: result)
        let third = frame(of: fixture.items[2], in: result)
        #expect(second.minY == first.minY)
        #expect(third.minY - first.maxY == 10)
    }

    @Test("wrapped intrinsic labels keep their single-line height")
    func wrappedIntrinsicLabels() {
        func render(width: Double) -> [CGRect] {
            let label = """
                display:inline-flex; align-items:center; padding:5px 10px; border:1px solid;
                font:12px Menlo; letter-spacing:0.1px
                """
            let fixture = flexFixture(
                container: "display:flex; flex-wrap:wrap; gap:8px; width:\(width)px",
                items: Array(repeating: label, count: 7),
                contents: ["four", "tri", "sevenxx", "eightxxx", "tencharsxx", "eightyyy", "two five"]
            )
            let result = LayoutEngine.render(
                fixture.document,
                css: fixture.css,
                viewport: CGSize(width: 1_000, height: 200)
            )
            return fixture.items.map { frame(of: $0, in: result) }
        }

        let wrapped = render(width: 403.68)
        let unwrapped = render(width: 800)
        #expect(wrapped[6].width == 80.609375)
        #expect(wrapped[5].height == wrapped[0].height)
        #expect(wrapped[6].height == wrapped[0].height)
        #expect(wrapped[5].minY > wrapped[0].minY)
        #expect(unwrapped.allSatisfy { $0.minY == unwrapped[0].minY })
    }

    @Test("justify-content distributes remaining space")
    func justifyContent() {
        let fixture = flexFixture(
            container: "display:flex; width:200px; justify-content:space-between",
            items: [
                "flex-basis:20px; height:10px", "flex-basis:20px; height:10px",
                "flex-basis:20px; height:10px",
            ]
        )
        let result = LayoutEngine.render(
            fixture.document,
            css: fixture.css,
            viewport: CGSize(width: 500, height: 200)
        )
        let first = frame(of: fixture.items[0], in: result)
        let second = frame(of: fixture.items[1], in: result)
        let third = frame(of: fixture.items[2], in: result)
        #expect(second.minX - first.maxX == 70)
        #expect(third.minX - second.maxX == 70)
    }

    @Test(arguments: [
        ("justify-content:center", "right:8px", 146, 38),
        ("justify-content:space-around", "bottom:7px", 56, 85),
        ("flex-direction:column-reverse", "align-self:flex-end", 92, 56),
        ("flex-direction:row-reverse", "margin:2px 6px 8px 4px", 86, 35),
        ("justify-content:center", "position:fixed", 56, 38),
    ])
    func staticFlexPositionAppliesOnlyOnAutoInsetAxes(container: String, child: String, x: Int, y: Int) throws
    {
        let document = HTMLParser.parse("<main><div><span>text</span><aside></aside></div></main>")
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:10px }
                main { position:relative; width:150px; height:80px; padding:6px }
                div { display:flex; width:90px; height:46px; padding:4px; align-items:center; \(container) }
                aside { position:absolute; width:18px; height:10px; \(child) }
                """,
            viewport: CGSize(width: 240, height: 160)
        )
        // Automatic insets align in the flex content box at (20,20). Explicit
        // insets resolve against the outer positioned padding box at (10,10).
        let aside = try #require(document.descendants.first { $0.tag == "aside" })
        #expect(frame(of: aside, in: result).origin == CGPoint(x: x, y: y))
    }

    @Test("column direction resolves the main axis vertically")
    func column() {
        let fixture = flexFixture(
            container: "display:flex; flex-direction:column; width:100px; height:180px",
            items: ["flex-grow:1; flex-basis:0px", "flex-grow:2; flex-basis:0px"]
        )
        let result = LayoutEngine.render(
            fixture.document,
            css: fixture.css,
            viewport: CGSize(width: 500, height: 300)
        )
        let first = frame(of: fixture.items[0], in: result)
        let second = frame(of: fixture.items[1], in: result)
        #expect(first.height == 60)
        #expect(second.height == 120)
        #expect(second.minY == first.maxY)
    }

    @Test(
        "A definite flex basis preserves the automatic column minimum",
        arguments: ["", "min-height:0", "overflow:auto"]
    )
    func columnMinimum(style: String) {
        let document = HTMLParser.parse("<main><section><div></div></section></main>")
        let result = LayoutEngine.render(
            document,
            css: """
                main { display:flex; flex-direction:column; width:120px }
                section { display:flex; flex:1 0 0; \(style) }
                div { width:100%; aspect-ratio:3/2 }
                """,
            viewport: CGSize(width: 320, height: 240)
        )
        let heights = document.descendants.filter { ["main", "section"].contains($0.tag) }
            .map { frame(of: $0, in: result).height }
        #expect(heights == (style.isEmpty ? [80, 80] : [0, 0]))
    }

    @Test("an auto-height column uses its items' natural main sizes")
    func autoHeightColumn() {
        let document = Node(tag: "#document")
        let body = Node(tag: "body")
        let flex = Node(tag: "div", attributes: ["id": "flex"])
        let first = Node(tag: "div", attributes: ["id": "first"])
        let second = Node(tag: "div", attributes: ["id": "second"])
        let following = Node(tag: "div", attributes: ["id": "following"])
        document.append(body)
        body.append(flex)
        flex.append(first)
        flex.append(second)
        body.append(following)
        let result = LayoutEngine.render(
            document,
            css: """
                #flex { display:flex; flex-direction:column; width:120px; row-gap:8px }
                #first { height:20px }
                #second { height:18px; flex-basis:50%; max-height:75% }
                #following { height:10px }
                """,
            viewport: CGSize(width: 500, height: 300)
        )
        let firstFrame = frame(of: first, in: result)
        let secondFrame = frame(of: second, in: result)
        let flexFrame = frame(of: flex, in: result)
        let followingFrame = frame(of: following, in: result)
        #expect(firstFrame.height == 20)
        #expect(secondFrame.height == 18)
        #expect(secondFrame.minY - firstFrame.maxY == 8)
        #expect(flexFrame.height == 46)
        #expect(followingFrame.minY == flexFrame.maxY)
    }

    @Test(
        "Percentage height limits use a definite flex item height after measuring its content",
        arguments: [
            ("120px", "auto", "100%", "overflow:auto", [120, 120, 120]),
            ("80px", "auto", "75%", "min-height:0", [80, 60, 60]),
            ("80px", "auto", "75%", "min-height:auto", [80, 60, 180]),
            ("auto", "auto", "50%", "overflow:auto", [180, 180, 180]),
            ("auto", "100px", "50%", "overflow:auto", [100, 50, 50]),
            ("0px", "auto", "100%", "overflow:auto", [0, 0, 0]),
            ("120px", "0px", "100%", "overflow:auto", [0, 0, 0]),
        ]
    )
    func columnPercentageLimit(
        height: String,
        basis: String,
        limit: String,
        childStyle: String,
        expected: [CGFloat]
    ) {
        let document = HTMLParser.parse(
            "<main><section><article><div><aside></aside></div></article></section></main>"
        )
        let result = LayoutEngine.render(
            document,
            css: """
                main, article { display:flex; flex-direction:column }
                main { height:\(height) }
                section { flex-basis:\(basis); min-height:0 }
                article { max-height:\(limit); overflow:hidden }
                div { flex:1; \(childStyle) }
                aside { height:180px }
                """,
            viewport: CGSize(width: 320, height: 240)
        )
        let heights = document.descendants.filter { ["section", "article", "div", "aside"].contains($0.tag) }
            .map { frame(of: $0, in: result).height }
        #expect(heights == expected + [180])
    }

    @Test("nested auto-height columns preserve wrapped text and later flow")
    func nestedAutoHeightColumns() {
        let document = Node(tag: "#document")
        let body = Node(tag: "body")
        let outer = Node(tag: "div", attributes: ["id": "outer"])
        let nested = Node(tag: "div", attributes: ["id": "nested"])
        let text = Node(tag: "#text", data: "several ordinary words wrap here")
        let tail = Node(tag: "div", attributes: ["id": "tail"])
        let following = Node(tag: "div", attributes: ["id": "following"])
        document.append(body)
        body.append(outer)
        outer.append(nested)
        nested.append(text)
        outer.append(tail)
        body.append(following)
        let result = LayoutEngine.render(
            document,
            css: """
                #outer { display:flex; flex-direction:column; width:70px; row-gap:7px }
                #nested { display:flex; flex-direction:column; flex-basis:50%; font-size:16px }
                #tail { height:9px }
                #following { height:10px }
                """,
            viewport: CGSize(width: 500, height: 300)
        )
        let nestedFrame = frame(of: nested, in: result)
        let tailFrame = frame(of: tail, in: result)
        let outerFrame = frame(of: outer, in: result)
        let followingFrame = frame(of: following, in: result)
        #expect(nestedFrame.height > 16)
        #expect(tailFrame.minY - nestedFrame.maxY == 7)
        #expect(outerFrame.height == nestedFrame.height + tailFrame.height + 7)
        #expect(followingFrame.minY == outerFrame.maxY)
    }

    @Test("A shrink-to-fit flex column takes the width of its widest transformed item")
    func intrinsicColumnWidth() throws {
        let document = HTMLParser.parse(
            """
            <div><span style="text-transform:uppercase">mix   ink</span><i></i></div>
            <div><span>MIX INK</span></div>
            <div style="flex-direction:row"><span>MIX INK</span><i></i></div>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                div { display:inline-flex; flex-direction:column; gap:7px; align-items:center;
                      font:20px/24px Arial; letter-spacing:1px }
                i { width:10px; height:8px }
                """,
            viewport: CGSize(width: 600, height: 140)
        )
        let frames = document.descendants.filter { $0.tag == "div" }.map { frame(of: $0, in: result) }
        try #require(frames.count == 3)
        #expect(frames[0].width == frames[1].width)
        #expect(frames[0].height == 39)
        #expect(frames[2].width == frames[1].width + 7 + 10)
    }

    /// The row is 40 high and the ratio is 2.
    @Test(
        "A row with a definite height transfers it through the ratio of a stretched item",
        arguments: [
            ("", "", 80, 40), ("width:50px", "", 80, 40), ("", "max-height:30px", 60, 30),
            ("", "margin:5px 0", 60, 30), ("", "max-width:50px", 50, 40), ("", "width:10px", 10, 40),
            ("align-items:start", "", 0, 0), ("flex-wrap:wrap", "", 0, 40), ("", "margin:auto 0", 0, 0),
            ("height:auto", "", 0, 0),
        ]
    )
    func stretchedRatio(row: String, item: String, width: Double, height: Double) throws {
        let document = HTMLParser.parse("<main style='\(row)'><i style='\(item)'></i></main>")
        let element = try #require(document.descendants.first { $0.tag == "i" })
        let result = LayoutEngine.render(
            document,
            css: "main { display:flex; width:200px; height:40px } i { aspect-ratio:2 }",
            viewport: CGSize(width: 400, height: 200)
        )
        #expect(result.frames[ObjectIdentifier(element)]?.size == CGSize(width: width, height: height))
    }

    @Test("Stretched items give their contents a definite height for measurement", arguments: [20, 60])
    func stretchedContents(height: Int) throws {
        let document = HTMLParser.parse("<main><div><p><i></i></p></div><section><i></i></section></main>")
        let engine = LayoutEngine(
            document,
            css: """
                main { display:flex; height:\(height)px } section { display:flex } p { height:50%; margin:0 }
                i { display:inline-block; aspect-ratio:2 } p i { height:100% }
                """,
            viewport: CGSize(width: 400, height: 200),
            images: [:],
            fonts: [:]
        )
        let frames = engine.paint(scroll: 0).frames
        let widths = ["div", "section"].compactMap { tag in
            document.descendants.first { $0.tag == tag }.flatMap { frames[ObjectIdentifier($0)]?.width }
        }
        #expect(widths == [CGFloat(height), CGFloat(height * 2)])
    }

    @Test("Non-stretched flex column items fit their contents", arguments: [280, 460])
    func columnCrossSize(width: Int) throws {
        let document = HTMLParser.parse(
            """
            <main>
                <div><section><b><i></i></b></section><aside></aside><section><b><i></i></b></section></div>
                <div style="align-self:stretch"></div>
                <div style="width:50%"></div>
            </main>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                main { display:flex; flex-direction:column; align-items:center; width:\(width)px }
                div { display:flex; min-height:20px }
                section { padding:2px; overflow:hidden }
                b { display:flex; width:100% }
                i { width:16px; height:16px }
                aside { flex:none; width:64px }
                """,
            viewport: CGSize(width: 600, height: 160)
        )
        let rows = document.descendants.filter { $0.tag == "div" }.map { frame(of: $0, in: result) }
        try #require(rows.count == 3)
        #expect(rows[0].width == 104)
        #expect(rows[0].midX == rows[1].midX)
        #expect(rows[1].width == CGFloat(width))
        #expect(rows[2].width == CGFloat(width) / 2)
    }

    /// The container is 300px in both directions. The child fills the item's content box.
    @Test(
        "Stretched items keep their cross-size limits",
        arguments: [
            ("column", "max-width:200px", 200, 200), ("column", "max-width:50%", 150, 150),
            ("column", "max-width:400px", 300, 300), ("column", "min-width:350px", 350, 350),
            ("column", "max-width:200px; padding:0 5%", 230, 200),
            ("column", "margin:0 10px; padding:0 5%", 280, 250),
            ("row", "max-height:120px", 120, 120), ("row", "max-height:50%", 150, 150),
            ("row", "max-height:400px", 300, 300), ("row", "min-height:350px", 350, 350),
            ("row", "max-height:120px; padding:5px 0", 130, 120),
        ] as [(String, String, CGFloat, CGFloat)]
    )
    func stretchLimits(direction: String, style: String, size: CGFloat, content: CGFloat) throws {
        let document = HTMLParser.parse("<main><div style='\(style)'><i></i></div></main>")
        let result = LayoutEngine.render(
            document,
            css: """
                main { display:flex; flex-direction:\(direction); width:300px; height:300px }
                i { display:block; height:100% }
                """,
            viewport: CGSize(width: 600, height: 400)
        )
        let boxes = try ["div", "i"].map { tag in
            frame(of: try #require(document.descendants.first { $0.tag == tag }), in: result)
        }
        #expect(boxes.map { direction == "row" ? $0.height : $0.width } == [size, content])
    }

    @Test("align-items center aligns cross-axis boxes")
    func alignItems() {
        let fixture = flexFixture(
            container: "display:flex; width:200px; height:100px; align-items:center",
            items: ["flex-basis:20px; width:20px; height:20px"]
        )
        let result = LayoutEngine.render(
            fixture.document,
            css: fixture.css,
            viewport: CGSize(width: 500, height: 200)
        )
        #expect(
            StyleSheet(fixture.css, viewportWidth: 500).style(for: fixture.container)["align-items"]
                == "center"
        )
        let container = frame(of: fixture.container, in: result)
        let item = frame(of: fixture.items[0], in: result)
        #expect(item.minY - container.minY == 40)
    }

    @Test("first baseline alignment uses text baselines and an empty item's synthesized baseline")
    func firstBaselineAlignment() throws {
        let fixture = flexFixture(
            container: "display:flex; width:240px; height:100px; align-items:baseline",
            items: [
                "width:40px; font-size:16px; line-height:20px",
                "width:40px; font-size:32px; line-height:40px",
                "width:40px; height:24px",
            ],
            contents: ["small", "large", nil]
        )
        let result = LayoutEngine.render(
            fixture.document,
            css: fixture.css,
            viewport: CGSize(width: 500, height: 200)
        )
        let smallBaseline = try #require(textOrigin("small", in: result))
        let largeBaseline = try #require(textOrigin("large", in: result))
        let empty = frame(of: fixture.items[2], in: result)
        #expect(abs(smallBaseline - largeBaseline) < 0.001)
        #expect(abs(empty.maxY - smallBaseline) < 0.001)
    }

    @Test("align-content distributes wrapped lines in the cross axis")
    func alignContent() {
        let fixture = flexFixture(
            container: "display:flex; width:100px; height:100px; flex-wrap:wrap; align-content:space-between",
            items: ["flex-basis:100px; height:20px", "flex-basis:100px; height:20px"]
        )
        let result = LayoutEngine.render(
            fixture.document,
            css: fixture.css,
            viewport: CGSize(width: 500, height: 200)
        )
        let first = frame(of: fixture.items[0], in: result)
        let second = frame(of: fixture.items[1], in: result)
        #expect(second.minY - first.minY == 80)
    }

    @Test(
        "The clamped sizes of the items decide whether a line grows or shrinks",
        arguments: [
            // 20 + 10 leave room, so the second item does not grow even though 90 + 10 fill the line.
            ("flex:0 1 90px; max-width:20px", "flex:0 1 10px", [20, 10]),
            // 90 + 50 overflow, so the second item does not grow and cannot shrink.
            ("flex:0 1 0px; min-width:90px", "flex:1 0 50px", [90, 50]),
        ]
    )
    func clampedSizesSelectFlexFactor(first: String, second: String, widths: [Double]) {
        let fixture = flexFixture(container: "display:flex; width:100px", items: [first, second])
        let result = LayoutEngine.render(
            fixture.document,
            css: fixture.css,
            viewport: CGSize(width: 500, height: 200)
        )
        #expect(fixture.items.map { Double(frame(of: $0, in: result).width) } == widths)
    }

    /// The container is 60 wide and high and the items are 10 wide.
    @Test(
        "A reversed or overflowing axis keeps the side that its alignment names",
        arguments: [
            ("flex-wrap:wrap-reverse; align-content:start", ["40px"], [0, 0]),
            ("flex-wrap:wrap-reverse; align-content:flex-start", ["40px"], [0, 20]),
            ("flex-wrap:wrap-reverse; align-content:end", ["40px"], [0, 20]),
            ("flex-wrap:wrap-reverse; align-content:flex-end", ["40px"], [0, 0]),
            ("flex-wrap:wrap; align-content:center", ["80px"], [0, -10]),
            ("flex-wrap:wrap; align-content:end", ["80px"], [0, -20]),
            ("flex-wrap:wrap; align-content:safe center", ["80px"], [0, 0]),
            ("flex-wrap:wrap; align-content:space-around", ["80px"], [0, 0]),
            ("align-items:center", ["80px"], [0, -10]), ("align-items:safe end", ["80px"], [0, 0]),
            ("flex-wrap:wrap-reverse; align-items:flex-start", ["40px"], [0, 20]),
            ("flex-wrap:wrap-reverse; align-items:start", ["40px"], [0, 0]),
            ("flex-direction:column; justify-content:center", ["80px"], [0, -10]),
            ("flex-direction:column; justify-content:safe center", ["80px"], [0, 0]),
            ("flex-direction:row-reverse", ["9px", "9px"], [50, 0, 40, 0]),
            ("flex-direction:row-reverse; justify-content:start", ["9px", "9px"], [10, 0, 0, 0]),
            ("flex-direction:row-reverse; justify-content:flex-end", ["9px", "9px"], [10, 0, 0, 0]),
            ("flex-direction:row-reverse; justify-content:space-between", ["9px", "9px"], [50, 0, 0, 0]),
            ("flex-direction:column-reverse", ["9px", "9px"], [0, 51, 0, 42]),
        ]
    )
    func alignmentInReversedOrOverflowingAxis(
        style: String,
        heights: [String],
        expected: [Double]
    ) {
        let fixture = flexFixture(
            container: "display:flex; width:60px; height:60px; \(style)",
            items: heights.map { "width:10px; height:\($0); flex:none" }
        )
        let result = LayoutEngine.render(
            fixture.document,
            css: "body { margin:0 } " + fixture.css,
            viewport: CGSize(width: 500, height: 200)
        )
        let origins = fixture.items.flatMap { item -> [Double] in
            let frame = frame(of: item, in: result)
            return [frame.minX, frame.minY]
        }
        #expect(origins == expected)
    }

    @Test("A column that can wrap fits its line to the items before it stretches them")
    func wrappingColumnFitsLine() {
        let fixture = flexFixture(
            container: """
                display:flex; flex-flow:column wrap; width:100px; height:60px; align-content:center
                """,
            items: ["width:10px; height:10px", "height:10px"]
        )
        let result = LayoutEngine.render(
            fixture.document,
            css: "body { margin:0 } " + fixture.css,
            viewport: CGSize(width: 500, height: 200)
        )
        for item in fixture.items {
            let frame = frame(of: item, in: result)
            #expect([frame.minX, frame.width] == [45, 10])
        }
    }

    @Test("inline-flex uses its intrinsic main size inside inline flow")
    func inlineFlexShrinkToFit() {
        let fixture = flexFixture(
            container: "display:inline-flex",
            items: ["width:30.25px; height:10px; flex:none", "width:19.75px; height:10px; flex:none"]
        )
        let result = LayoutEngine.render(
            fixture.document,
            css: fixture.css,
            viewport: CGSize(width: 500, height: 200),
            scale: 1.1
        )
        let container = frame(of: fixture.container, in: result)
        let first = frame(of: fixture.items[0], in: result)
        let second = frame(of: fixture.items[1], in: result)
        #expect(container.width == 50)
        #expect(first.width == 30.25)
        #expect(second.width == 19.75)
        #expect(second.minX == first.maxX)
    }

    @Test("Nested flex items contribute their full width before flex shrinking", arguments: [140, 170])
    func nestedContributions(available: Int) {
        for (sizing, itemStyle, expected): (String, String, CGFloat) in [
            ("max-content", "min-width:0", 400),
            ("max-content", "flex:0 0 140px; min-width:0", 280),
            ("max-content", "flex:0 0 140px", 400),
            ("max-content", "flex:0 0 140px; width:160px", 320),
            ("240px", "min-width:0", 240),
            ("240px", "width:50%", 240),
            ("240px", "flex:0 0 80px; width:50%", 240),
            ("max-content", "width:50%", 400),
            ("max-content", "flex:0 0 80px; width:50%", 400),
        ] {
            let fixture = flexFixture(
                container: "display:flex; width:\(sizing)",
                items: Array(repeating: "display:flex; \(itemStyle)", count: 2)
            )
            for item in fixture.items {
                item.append(Node(tag: "div"))
                item.append(Node(tag: "div"))
            }
            let result = LayoutEngine.render(
                fixture.document,
                css: fixture.css + "body { margin:0 } #flex > div > div { width:100px }",
                viewport: CGSize(width: available, height: 200)
            )
            #expect(width(of: fixture.container, in: result) == expected)
            #expect(frame(of: fixture.items[0].children[1], in: result).minX == expected / 4)
        }
    }

    @Test(
        "A percentage child resolves against the flex item's final width",
        arguments: [(240, 40, 100), (180, 28, 50), (180, 220, 100)]
    )
    func percentageChild(available: Int, content: Int, percentage: Int) {
        let fixture = flexFixture(
            container: "display:flex; width:\(available)px",
            items: ["flex-shrink:0", "flex-grow:1"]
        )
        let child = Node(tag: "div")
        child.append(Node(tag: "i"))
        fixture.items[0].append(child)
        let result = LayoutEngine.render(
            fixture.document,
            css: fixture.css
                + "#item0 > div { display:flex; width:\(percentage)% } i { width:\(content)px }",
            viewport: CGSize(width: 320, height: 80)
        )
        #expect(width(of: fixture.items[0], in: result) == CGFloat(content))
        #expect(width(of: child, in: result) == CGFloat(content * percentage) / 100)
        #expect(width(of: fixture.items[1], in: result) == CGFloat(max(0, available - content)))
    }

    @Test("A shrink-to-fit flex row allows its nested items to wrap", arguments: [140, 170])
    func nestedWrapping(available: Int) {
        let fixture = flexFixture(
            container: "position:absolute; left:0; display:flex",
            items: ["display:flex; flex-wrap:wrap"]
        )
        let item = fixture.items[0]
        item.append(Node(tag: "div"))
        item.append(Node(tag: "div"))
        let result = LayoutEngine.render(
            fixture.document,
            css: fixture.css
                + "body { position:relative; margin:0 } #item0 > div { flex:none; width:100px; height:10px }",
            viewport: CGSize(width: available, height: 200)
        )
        #expect(width(of: fixture.container, in: result) == CGFloat(available))
        #expect(frame(of: item.children[1], in: result).minY == frame(of: item.children[0], in: result).maxY)
    }

    @Test func visibleHyphensReduceTheFlexMinimumEvenWithBreakWord() {
        let fixture = flexFixture(
            container: "display:flex; width:1px; align-items:flex-start; font:16px/20px Menlo",
            items: ["overflow-wrap:break-word", "", "white-space:nowrap"],
            contents: ["rain-bow", "rain-", "rain-bow"]
        )
        let result = LayoutEngine.render(
            fixture.document,
            css: fixture.css,
            viewport: CGSize(width: 300, height: 200)
        )
        let frames = fixture.items.map { frame(of: $0, in: result) }
        #expect(frames[0].width == frames[1].width)
        #expect(frames[0].height == 40)
        #expect(frames[2].width > frames[0].width)
        #expect(frames[2].height == 20)
    }

    @Test(
        "Only intrinsic word breaks reduce the automatic flex minimum",
        arguments: ["overflow-wrap:anywhere", "word-break:break-all"]
    )
    func wordBreakMinimum(style: String) {
        let fixture = flexFixture(
            container: "display:flex; width:160px; align-items:flex-start; font:16px/20px Menlo",
            items: ["flex:1; overflow-wrap:break-word", "flex:1; \(style)"],
            contents: ["yellowjacket", "grasshoppers"]
        )
        let result = LayoutEngine.render(
            fixture.document,
            css: fixture.css,
            viewport: CGSize(width: 300, height: 200)
        )
        let first = frame(of: fixture.items[0], in: result)
        let second = frame(of: fixture.items[1], in: result)
        #expect(first.width > 80)
        #expect(first.height == 20)
        #expect(second.maxX == frame(of: fixture.container, in: result).maxX)
        #expect(second.height > first.height)
    }

    @Test("Content-based shrink uses full bases and respects automatic minima", arguments: [60, 90])
    func shrinkFromContent(available: Int) {
        for style in ["", "min-width:0", "overflow:auto"] {
            let fixture = flexFixture(
                container: "display:flex; width:\(available)px; white-space:nowrap",
                items: [style, style]
            )
            for item in fixture.items { item.append(Node(tag: "span")) }
            let result = LayoutEngine.render(
                fixture.document,
                css: fixture.css
                    + "span { display:inline-block; width:24px } #item1 span { width:120px }",
                viewport: CGSize(width: 320, height: 80)
            )
            // Both items scale by the same fraction unless their content is the minimum.
            let unit = style.isEmpty ? 24 : CGFloat(available) / 6
            #expect(width(of: fixture.items[0], in: result) == unit)
            #expect(width(of: fixture.items[1], in: result) == 5 * unit)
        }
    }

    @Test("A max-content row fits the measured widths of its text items without shrinking them")
    func fractionalContributions() {
        let fixture = flexFixture(
            container: "display:flex; width:max-content; gap:3px; font:13px Menlo; letter-spacing:0.3px",
            items: ["flex:none", "flex:none"],
            contents: ["sun", "moon"]
        )
        let result = LayoutEngine.render(
            fixture.document,
            css: fixture.css,
            viewport: CGSize(width: 500, height: 200)
        )
        let last = frame(of: fixture.items[1], in: result)
        #expect(last.maxX == frame(of: fixture.container, in: result).maxX)
    }

    @Test("order changes visual order while preserving source node identity")
    func order() {
        let fixture = flexFixture(
            container: "display:flex; width:100px",
            items: ["order:2; flex-basis:20px", "order:1; flex-basis:20px"]
        )
        let result = LayoutEngine.render(
            fixture.document,
            css: fixture.css,
            viewport: CGSize(width: 500, height: 200)
        )
        #expect(frame(of: fixture.items[1], in: result).minX < frame(of: fixture.items[0], in: result).minX)
    }

    @Test("content-box flex items apply min-width and max-width to content size")
    func contentBoxFlexWidthLimits() {
        let growing = flexFixture(
            container: "display:flex; width:400px; gap:10px 20px",
            items: [
                "flex:1 0 0px; max-width:50px; padding:0 10px; border:2px solid black; height:20px",
                "flex:1 0 0px; height:20px",
            ]
        )
        let growingResult = LayoutEngine.render(
            growing.document,
            css: growing.css,
            viewport: CGSize(width: 500, height: 200)
        )
        let grown = frame(of: growing.items[0], in: growingResult)
        let sibling = frame(of: growing.items[1], in: growingResult)
        // max-width: 50px content + 20px padding + 4px border = 74px border box
        #expect(grown.width == 74)
        // Two-token gap uses column gap (20px) in a row flex container
        #expect(sibling.minX - grown.maxX == 20)

        let shrinking = flexFixture(
            container: "display:flex; width:300px",
            items: [
                "flex:0 1 200px; min-width:80px; padding:0 5px; height:20px",
                "flex:0 0 260px; height:20px",
            ]
        )
        let shrinkingResult = LayoutEngine.render(
            shrinking.document,
            css: shrinking.css,
            viewport: CGSize(width: 500, height: 200)
        )
        let shrunk = frame(of: shrinking.items[0], in: shrinkingResult)
        // min-width: 80px content + 10px padding = 90px border box
        #expect(shrunk.width == 90)
    }

    @Test("flex-flow and -webkit-flex-flow control flex direction and wrapping")
    func flexFlowShorthandLayout() {
        for property in ["flex-flow", "-webkit-flex-flow"] {
            let column = flexFixture(
                container: "display:flex; \(property):column; width:100px",
                items: ["width:40px; height:20px", "width:40px; height:30px"]
            )
            let columnResult = LayoutEngine.render(
                column.document,
                css: column.css,
                viewport: CGSize(width: 200, height: 200)
            )
            let colFirst = frame(of: column.items[0], in: columnResult)
            let colSecond = frame(of: column.items[1], in: columnResult)
            #expect(colSecond.minX == colFirst.minX)
            #expect(colSecond.minY == colFirst.maxY)
        }

        let wrapped = flexFixture(
            container: "display:flex; flex-flow:row wrap; width:100px",
            items: ["flex:none; width:60px; height:20px", "flex:none; width:60px; height:25px"]
        )
        let wrappedResult = LayoutEngine.render(
            wrapped.document,
            css: wrapped.css,
            viewport: CGSize(width: 200, height: 200)
        )
        let wrapFirst = frame(of: wrapped.items[0], in: wrappedResult)
        let wrapSecond = frame(of: wrapped.items[1], in: wrappedResult)
        #expect(wrapSecond.minX == wrapFirst.minX)
        #expect(wrapSecond.minY == wrapFirst.maxY)
    }

    @Test("Intrinsic flex-basis keywords ignore specified main size and honor box sizing")
    func intrinsicFlexBasisKeywords() {
        let rowCases: [(String, CGFloat)] = [
            ("flex:0 0 content; width:20px", 80),
            ("flex:0 0 content; width:200px", 80),
            ("flex:0 0 min-content; width:200px", 50),
            ("flex:0 0 max-content; width:20px", 80),
            ("flex:0 0 fit-content(65px); width:200px", 65),
            ("flex:0 0 fit-content(65px); padding:0 5px", 75),
            ("flex:0 0 fit-content(65px); padding:0 5px; box-sizing:border-box", 65),
            ("flex:0 0 fit-content(20px)", 50),
            ("flex:0 0 fit-content(150px)", 80),
        ]
        for (itemStyle, expected) in rowCases {
            for containerStyle in ["display:flex; width:300px", "display:inline-flex"] {
                let fixture = flexFixture(container: containerStyle, items: [itemStyle])
                let first = Node(tag: "b")
                let second = Node(tag: "i")
                fixture.items[0].append(first)
                fixture.items[0].append(second)
                let result = LayoutEngine.render(
                    fixture.document,
                    css: """
                        body { margin:0 }
                        \(fixture.css)
                        b, i { display:inline-block; height:10px }
                        b { width:30px }
                        i { width:50px }
                        """,
                    viewport: CGSize(width: 400, height: 200)
                )
                #expect(width(of: fixture.items[0], in: result) == expected)
                if containerStyle == "display:inline-flex" {
                    #expect(width(of: fixture.container, in: result) == expected)
                }
            }
        }

        for (available, expected): (Int, CGFloat) in [(40, 50), (64, 64), (120, 80)] {
            let fixture = flexFixture(
                container: "display:flex; width:\(available)px",
                items: ["flex:0 0 fit-content; width:200px"]
            )
            fixture.items[0].append(Node(tag: "b"))
            fixture.items[0].append(Node(tag: "i"))
            let result = LayoutEngine.render(
                fixture.document,
                css: """
                    body { margin:0 }
                    \(fixture.css)
                    b, i { display:inline-block; height:10px }
                    b { width:30px }
                    i { width:50px }
                    """,
                viewport: CGSize(width: 400, height: 200)
            )
            #expect(width(of: fixture.items[0], in: result) == expected)
        }

        let columnKeywords = ["content", "min-content", "max-content", "fit-content", "fit-content(80px)"]
        let columnFixture = flexFixture(
            container: "display:flex; flex-direction:column; width:120px",
            items: columnKeywords.map { "flex:0 0 \($0); height:150px" }
        )
        for item in columnFixture.items {
            item.append(Node(tag: "span"))
        }
        let columnResult = LayoutEngine.render(
            columnFixture.document,
            css: """
                body { margin:0 }
                \(columnFixture.css)
                span { display:block; height:32px }
                """,
            viewport: CGSize(width: 400, height: 400)
        )
        for item in columnFixture.items {
            #expect(frame(of: item, in: columnResult).height == 32)
        }
    }

    @Test("Wrapping column flex containers shrink-to-fit across all wrapped columns")
    func wrappingColumnShrinkToFit() {
        let basic = flexFixture(
            container: "display:inline-flex; flex-direction:column; flex-wrap:wrap; height:100px",
            items: ["width:40px; height:60px", "width:50px; height:60px", "width:30px; height:40px"]
        )
        let basicResult = LayoutEngine.render(
            basic.document,
            css: "body { margin:0 } " + basic.css,
            viewport: CGSize(width: 400, height: 200)
        )
        #expect(width(of: basic.container, in: basicResult) == 90)
        #expect(frame(of: basic.items[1], in: basicResult).minX == 40)

        let gapped = flexFixture(
            container:
                "display:inline-flex; flex-direction:column; flex-wrap:wrap; height:100px; column-gap:12px",
            items: ["width:40px; height:60px", "width:50px; height:60px", "width:30px; height:40px"]
        )
        let gappedResult = LayoutEngine.render(
            gapped.document,
            css: "body { margin:0 } " + gapped.css,
            viewport: CGSize(width: 400, height: 200)
        )
        #expect(width(of: gapped.container, in: gappedResult) == 102)
        #expect(frame(of: gapped.items[1], in: gappedResult).minX == 52)

        let rowGapped = flexFixture(
            container:
                "display:inline-flex; flex-direction:column; flex-wrap:wrap; height:90px; row-gap:20px; column-gap:10px",
            items: ["width:30px; height:40px", "width:40px; height:40px", "width:50px; height:40px"]
        )
        let rowGappedResult = LayoutEngine.render(
            rowGapped.document,
            css: "body { margin:0 } " + rowGapped.css,
            viewport: CGSize(width: 400, height: 200)
        )
        #expect(width(of: rowGapped.container, in: rowGappedResult) == 140)

        let ordered = flexFixture(
            container: "display:inline-flex; flex-direction:column; flex-wrap:wrap; height:100px",
            items: [
                "order:2; width:40px; height:60px",
                "order:1; width:30px; height:60px",
                "order:3; width:50px; height:40px",
            ]
        )
        let orderedResult = LayoutEngine.render(
            ordered.document,
            css: "body { margin:0 } " + ordered.css,
            viewport: CGSize(width: 400, height: 200)
        )
        #expect(width(of: ordered.container, in: orderedResult) == 80)

        let indefinite = flexFixture(
            container: "display:inline-flex; flex-direction:column; flex-wrap:wrap; column-gap:12px",
            items: ["width:40px; height:60px", "width:50px; height:60px", "width:30px; height:40px"]
        )
        let indefiniteResult = LayoutEngine.render(
            indefinite.document,
            css: "body { margin:0 } " + indefinite.css,
            viewport: CGSize(width: 400, height: 200)
        )
        #expect(width(of: indefinite.container, in: indefiniteResult) == 50)

        let percentDoc = HTMLParser.parse(
            "<main><div id='flex'><p></p><q></q></div></main>"
        )
        let percentFlex = percentDoc.descendants.first { $0.attributes["id"] == "flex" }!
        let percentResult = LayoutEngine.render(
            percentDoc,
            css: """
                body { margin:0 }
                main { height:100px }
                #flex { display:inline-flex; flex-direction:column; flex-wrap:wrap; height:100% }
                p { margin:0; width:40px; height:60px }
                q { margin:0; width:50px; height:60px }
                """,
            viewport: CGSize(width: 400, height: 200)
        )
        #expect(width(of: percentFlex, in: percentResult) == 90)
    }

    private func flexFixture(
        container: String,
        items: [String],
        contents: [String?] = []
    ) -> (document: Node, container: Node, items: [Node], css: String) {
        let document = Node(tag: "#document")
        let body = Node(tag: "body")
        let flex = Node(tag: "div", attributes: ["id": "flex"])
        document.append(body)
        body.append(flex)
        var nodes: [Node] = []
        var rules = ["#flex { \(container) }"]
        for (index, style) in items.enumerated() {
            let id = "item\(index)"
            let node = Node(tag: "div", attributes: ["id": id])
            if index < contents.count, let content = contents[index] {
                node.append(Node(tag: "#text", data: content))
            }
            flex.append(node)
            nodes.append(node)
            rules.append("#\(id) { \(style) }")
        }
        return (document, flex, nodes, rules.joined(separator: "\n"))
    }

    private func frame(of node: Node, in result: LayoutResult) -> CGRect {
        result.frames[ObjectIdentifier(node)]!
    }

    private func width(of node: Node, in result: LayoutResult) -> CGFloat {
        frame(of: node, in: result).width
    }

    private func textOrigin(_ text: String, in result: LayoutResult) -> Double? {
        for command in result.displayList.commands {
            if case .text(let value, _, _, let origin, _) = command, value == text { return Double(origin.y) }
        }
        return nil
    }

    @Test("row flex supports separate first-baseline and last-baseline groups and column falls back to end")
    func flexLastBaselineAlignment() throws {
        let document = HTMLParser.parse(
            """
            <!DOCTYPE html><body>
              <div id="row">
                <div id="f1">FirstA</div>
                <div id="f2">FirstB</div>
                <div id="l1">Top<br>LastA</div>
                <div id="l2">LastB</div>
              </div>
              <div id="col"><div id="c1">ColEnd</div></div>
            </body>
            """
        )
        let css = """
            body { margin: 0; font: 16px/20px Times; }
            #row { display: flex; height: 100px; }
            #f1 { align-self: first baseline; font-size: 14px; padding-top: 12px; }
            #f2 { align-self: first baseline; font-size: 26px; }
            #l1 { align-self: last baseline; }
            #l2 { align-self: last baseline; padding-bottom: 18px; }
            #col { display: flex; flex-direction: column; width: 200px; align-items: last baseline; }
            #c1 { width: 60px; height: 20px; }
            """
        let result = LayoutEngine.render(document, css: css, viewport: CGSize(width: 400, height: 300))
        func frame(_ id: String) throws -> CGRect {
            let node = try #require(document.descendants.first { $0["id"] == id })
            return try #require(result.frames[ObjectIdentifier(node)])
        }

        let firstA = try #require(textOrigin("FirstA", in: result))
        let firstB = try #require(textOrigin("FirstB", in: result))
        #expect(abs(firstA - firstB) < 0.5)

        let lastA = try #require(textOrigin("LastA", in: result))
        let lastB = try #require(textOrigin("LastB", in: result))
        #expect(abs(lastA - lastB) < 0.5)
        // Last-baseline group is anchored to the cross-end edge (y = 100).
        #expect(abs((try frame("l2")).maxY - 100) < 0.5)

        // Column flex falls back `last baseline` to `end`.
        #expect(try frame("c1").maxX == 200)
    }

    @Test("visibility: collapse collapses flex item main size while preserving line cross-size strut")
    func visibilityCollapsePreservesCrossStrut() throws {
        // Row: collapsed tall item frees main width & gap while keeping container height at 80px
        // (unlike display: none which shrinks height, and visibility: hidden which keeps width).
        let row = flexFixture(
            container: "display:flex; width:200px; gap:10px; align-items:flex-start",
            items: [
                "flex:0 0 80px; height:80px; visibility:collapse; background:rgb(255,0,0)",
                "flex:1 0 40px; height:20px; background:rgb(0,0,255)",
            ]
        )
        let rowResult = LayoutEngine.render(
            row.document,
            css: row.css,
            viewport: CGSize(width: 300, height: 200)
        )
        let rowContainer = frame(of: row.container, in: rowResult)
        let collapsedItem = frame(of: row.items[0], in: rowResult)
        let sibling = frame(of: row.items[1], in: rowResult)
        #expect(collapsedItem.size == .zero)
        #expect(sibling.minX - rowContainer.minX == 0)
        #expect(sibling.width == 200)
        #expect(rowContainer.height == 80)

        // Collapsed item emits no paint commands for its red background.
        let hasRedFill = rowResult.displayList.commands.contains { command in
            if case .fill(_, let color, _) = command {
                return color.x > 0.9 && color.y < 0.1 && color.z < 0.1
            }
            return false
        }
        #expect(!hasRedFill)

        // A visibility: visible descendant inside a collapsed flex item is also removed from rendering.
        let nestedDoc = HTMLParser.parse(
            """
            <!doctype html><div id="c"><div id="collapsed"><div id="inner"></div></div><div id="sib"></div></div>
            """
        )
        let nestedResult = LayoutEngine.render(
            nestedDoc,
            css: """
                body { margin: 0 }
                #c { display: flex; width: 200px }
                #collapsed { flex: 0 0 80px; height: 80px; visibility: collapse }
                #inner { width: 40px; height: 40px; visibility: visible; background: rgb(255, 0, 0) }
                #sib { flex: 1 0 40px; height: 20px; background: rgb(0, 0, 255) }
                """,
            viewport: CGSize(width: 300, height: 200)
        )
        let nestedHasRedFill = nestedResult.displayList.commands.contains { command in
            if case .fill(_, let color, _) = command {
                return color.x > 0.9 && color.y < 0.1 && color.z < 0.1
            }
            return false
        }
        #expect(!nestedHasRedFill)
        let nestedContainer = try #require(nestedDoc.descendants.first { $0["id"] == "c" })
        #expect(frame(of: nestedContainer, in: nestedResult).height == 80)

        // Compare against display: none (shrinks height) and visibility: hidden (keeps width).
        let noneRow = flexFixture(
            container: "display:flex; width:200px; gap:10px; align-items:flex-start",
            items: ["flex:0 0 80px; height:80px; display:none", "flex:1 0 40px; height:20px"]
        )
        let noneResult = LayoutEngine.render(
            noneRow.document,
            css: noneRow.css,
            viewport: CGSize(width: 300, height: 200)
        )
        #expect(frame(of: noneRow.container, in: noneResult).height == 20)

        let hiddenRow = flexFixture(
            container: "display:flex; width:200px; gap:10px; align-items:flex-start",
            items: ["flex:0 0 80px; height:80px; visibility:hidden", "flex:1 0 40px; height:20px"]
        )
        let hiddenResult = LayoutEngine.render(
            hiddenRow.document,
            css: hiddenRow.css,
            viewport: CGSize(width: 300, height: 200)
        )
        let hiddenContainer = frame(of: hiddenRow.container, in: hiddenResult)
        #expect(frame(of: hiddenRow.items[1], in: hiddenResult).minX - hiddenContainer.minX == 90)
        #expect(hiddenContainer.height == 80)

        // Column: wide collapsed item keeps cross width strut while collapsing height & gap.
        let col = flexFixture(
            container:
                "display:flex; flex-direction:column; width:fit-content; gap:10px; align-items:flex-start",
            items: ["width:120px; height:50px; visibility:collapse", "width:40px; height:20px"]
        )
        let colResult = LayoutEngine.render(
            col.document,
            css: col.css,
            viewport: CGSize(width: 300, height: 200)
        )
        let colContainer = frame(of: col.container, in: colResult)
        #expect(colContainer.width == 120)
        #expect(frame(of: col.items[0], in: colResult).size == .zero)
        #expect(frame(of: col.items[1], in: colResult).minY - colContainer.minY == 0)
        #expect(colContainer.height == 20)

        // Multi-line wrap + gap: collapsing an item pulls the next line up with no phantom gap
        // while keeping the collapsed item's line cross-size strut.
        let wrapped = flexFixture(
            container: "display:flex; flex-wrap:wrap; width:200px; gap:10px; align-items:flex-start",
            items: [
                "flex:0 0 100px; height:60px; visibility:collapse",
                "flex:0 0 80px; height:20px",
                "flex:0 0 80px; height:20px",
            ]
        )
        let wrappedResult = LayoutEngine.render(
            wrapped.document,
            css: wrapped.css,
            viewport: CGSize(width: 300, height: 200)
        )
        let wrappedContainer = frame(of: wrapped.container, in: wrappedResult)
        let second = frame(of: wrapped.items[1], in: wrappedResult)
        let third = frame(of: wrapped.items[2], in: wrappedResult)
        #expect(second.minX - wrappedContainer.minX == 0 && second.minY - wrappedContainer.minY == 0)
        #expect(third.minX - wrappedContainer.minX == 90 && third.minY - wrappedContainer.minY == 0)
        #expect(wrappedContainer.height == 60)
    }

    @Test("RTL flex rows reverse item order and respect justify-content directionality")
    func rtlRowOrderingAndJustifyContent() {
        func xs(
            container: String,
            items: [String] = ["width:30px; height:20px", "width:40px; height:20px"]
        ) -> [CGFloat] {
            let fixture = flexFixture(container: container, items: items)
            let result = LayoutEngine.render(
                fixture.document,
                css: fixture.css,
                viewport: CGSize(width: 300, height: 200)
            )
            let origin = frame(of: fixture.container, in: result).minX
            return fixture.items.map { frame(of: $0, in: result).minX - origin }
        }

        // direction: rtl; flex-direction: row starts at the right edge (200 - 30 = 170, then 130).
        #expect(xs(container: "display:flex; direction:rtl; width:200px") == [170, 130])
        #expect(
            xs(container: "display:flex; direction:rtl; width:200px; justify-content:flex-start")
                == [170, 130]
        )
        #expect(
            xs(container: "display:flex; direction:rtl; width:200px; justify-content:start")
                == [170, 130]
        )
        #expect(
            xs(container: "display:flex; direction:rtl; width:200px; justify-content:right")
                == [170, 130]
        )
        // flex-end, end, and left pack toward the left edge while keeping RTL item order.
        #expect(
            xs(container: "display:flex; direction:rtl; width:200px; justify-content:flex-end")
                == [40, 0]
        )
        #expect(
            xs(container: "display:flex; direction:rtl; width:200px; justify-content:end")
                == [40, 0]
        )
        #expect(
            xs(container: "display:flex; direction:rtl; width:200px; justify-content:left")
                == [40, 0]
        )
        // center, space-between, space-around, and space-evenly keep RTL order.
        #expect(
            xs(container: "display:flex; direction:rtl; width:200px; justify-content:center")
                == [105, 65]
        )
        #expect(
            xs(container: "display:flex; direction:rtl; width:200px; justify-content:space-between")
                == [170, 0]
        )
        #expect(
            xs(container: "display:flex; direction:rtl; width:200px; justify-content:space-around")
                == [137.5, 32.5]
        )
        #expect(
            xs(container: "display:flex; direction:rtl; width:190px; justify-content:space-evenly")
                == [120, 40]
        )

        // direction: rtl; flex-direction: row-reverse runs left-to-right from the left edge.
        let rowRev = "display:flex; direction:rtl; flex-direction:row-reverse; width:200px"
        #expect(xs(container: rowRev) == [0, 30])
        #expect(xs(container: "\(rowRev); justify-content:flex-start") == [0, 30])
        #expect(xs(container: "\(rowRev); justify-content:flex-end") == [130, 160])
        #expect(xs(container: "\(rowRev); justify-content:start") == [130, 160])
        #expect(xs(container: "\(rowRev); justify-content:end") == [0, 30])
        #expect(xs(container: "\(rowRev); justify-content:left") == [0, 30])
        #expect(xs(container: "\(rowRev); justify-content:right") == [130, 160])
        #expect(xs(container: "\(rowRev); justify-content:space-between") == [0, 160])

        // Overflow with safe/space-* alignment pins the writing-mode start edge (right for RTL).
        let overflowItems = ["flex:0 0 80px; height:20px", "flex:0 0 60px; height:20px"]
        #expect(
            xs(
                container: "display:flex; direction:rtl; width:100px; justify-content:safe center",
                items: overflowItems
            ) == [20, -40]
        )
        #expect(
            xs(
                container: "display:flex; direction:rtl; width:100px; justify-content:safe left",
                items: overflowItems
            ) == [20, -40]
        )
        #expect(
            xs(
                container: "display:flex; direction:rtl; width:100px; justify-content:space-evenly",
                items: overflowItems
            ) == [20, -40]
        )
        #expect(
            xs(
                container:
                    "display:flex; direction:rtl; flex-direction:row-reverse; width:100px; justify-content:safe center",
                items: overflowItems
            ) == [-40, 40]
        )
        #expect(
            xs(
                container:
                    "display:flex; direction:rtl; flex-direction:row-reverse; width:100px; justify-content:space-between",
                items: overflowItems
            ) == [0, 80]
        )

        // Wrapping places items right-to-left on each line, keeping line order top-to-bottom.
        let wrapped = flexFixture(
            container: "display:flex; direction:rtl; flex-wrap:wrap; width:100px; gap:10px",
            items: [
                "flex:0 0 40px; height:20px",
                "flex:0 0 40px; height:20px",
                "flex:0 0 40px; height:20px",
            ]
        )
        let wrappedResult = LayoutEngine.render(
            wrapped.document,
            css: wrapped.css,
            viewport: CGSize(width: 300, height: 200)
        )
        let origin = frame(of: wrapped.container, in: wrappedResult)
        let frames = wrapped.items.map { frame(of: $0, in: wrappedResult) }
        #expect(frames[0].minX - origin.minX == 60 && frames[0].minY - origin.minY == 0)
        #expect(frames[1].minX - origin.minX == 10 && frames[1].minY - origin.minY == 0)
        #expect(frames[2].minX - origin.minX == 60 && frames[2].minY - origin.minY == 30)

        // Physical left/right margins stay on their physical edges inside RTL rows.
        let margins = flexFixture(
            container: "display:flex; direction:rtl; width:200px",
            items: ["width:30px; height:20px; margin:0 10px 0 5px", "width:40px; height:20px"]
        )
        let marginResult = LayoutEngine.render(
            margins.document,
            css: margins.css,
            viewport: CGSize(width: 300, height: 200)
        )
        let mOrigin = frame(of: margins.container, in: marginResult).minX
        #expect(frame(of: margins.items[0], in: marginResult).minX - mOrigin == 160)
        #expect(frame(of: margins.items[1], in: marginResult).minX - mOrigin == 115)
    }

    @Test("margin-trim trims edge margins across flex directions, wrapping, RTL, and preserves auto margins")
    func marginTrimFlex() {
        // 1. Row & row-reverse with block and inline trimming (LTR & RTL).
        let row = flexFixture(
            container: "display:inline-flex; margin-trim:block inline",
            items: [
                "width:30px; height:20px; margin:6px 8px 10px 12px",
                "width:40px; height:20px; margin:6px 14px 10px 4px",
            ]
        )
        let rowResult = LayoutEngine.render(
            row.document,
            css: row.css,
            viewport: CGSize(width: 300, height: 200)
        )
        let rowContainer = frame(of: row.container, in: rowResult)
        let r0 = frame(of: row.items[0], in: rowResult)
        let r1 = frame(of: row.items[1], in: rowResult)
        // Item 0 loses top(6), bottom(10), left(12); keeps right(8).
        // Item 1 loses top(6), bottom(10), right(14); keeps left(4).
        #expect(rowContainer.width == 82)
        #expect(rowContainer.height == 20)
        #expect(r0.minX - rowContainer.minX == 0 && r0.minY - rowContainer.minY == 0)
        #expect(r1.minX - rowContainer.minX == 42 && r1.minY - rowContainer.minY == 0)

        // Row-reverse (LTR): item 0 is at right edge (inline-end), item 1 is at left edge (inline-start).
        let rowRev = flexFixture(
            container: "display:flex; flex-direction:row-reverse; width:100px; margin-trim:inline-start",
            items: [
                "width:30px; height:20px; margin:0 10px 0 5px",
                "width:30px; height:20px; margin:0 4px 0 12px",
            ]
        )
        let rowRevResult = LayoutEngine.render(
            rowRev.document,
            css: rowRev.css,
            viewport: CGSize(width: 300, height: 200)
        )
        let rrBox = frame(of: rowRev.container, in: rowRevResult)
        let rr0 = frame(of: rowRev.items[0], in: rowRevResult)
        let rr1 = frame(of: rowRev.items[1], in: rowRevResult)
        // Item 0 keeps right(10) and left(5); item 1 loses left(12) and keeps right(4).
        // Total occupied = 30 + 4 + 5 + 30 + 10 = 79; free = 21 on the left (flex-start = right).
        #expect(rr0.maxX - rrBox.minX == 90)
        #expect(rr1.maxX - rrBox.minX == 51)

        // RTL row: inline-start is right (item 0's right margin), inline-end is left (item 1's left margin).
        let rtlRow = flexFixture(
            container: "display:flex; direction:rtl; width:100px; margin-trim:inline-start",
            items: [
                "width:30px; height:20px; margin:0 10px 0 5px",
                "width:30px; height:20px; margin:0 4px 0 12px",
            ]
        )
        let rtlResult = LayoutEngine.render(
            rtlRow.document,
            css: rtlRow.css,
            viewport: CGSize(width: 300, height: 200)
        )
        let rtlBox = frame(of: rtlRow.container, in: rtlResult)
        let rtl0 = frame(of: rtlRow.items[0], in: rtlResult)
        let rtl1 = frame(of: rtlRow.items[1], in: rtlResult)
        // Item 0 loses right(10), starts flush at right edge (x = 70); item 1 is at 70 - 5 - 4 - 30 = 31.
        #expect(rtl0.minX - rtlBox.minX == 70)
        #expect(rtl1.minX - rtlBox.minX == 31)

        // 2. Column & column-reverse with block-start / block-end and inline trimming.
        let colRev = flexFixture(
            container:
                "display:flex; flex-direction:column-reverse; width:100px; margin-trim:block-start inline-start inline-end",
            items: [
                "width:40px; height:20px; margin:8px 10px 12px 6px",
                "width:40px; height:20px; margin:14px 10px 6px 6px",
            ]
        )
        let colRevResult = LayoutEngine.render(
            colRev.document,
            css: colRev.css,
            viewport: CGSize(width: 300, height: 200)
        )
        let crBox = frame(of: colRev.container, in: colRevResult)
        let cr0 = frame(of: colRev.items[0], in: colRevResult)
        let cr1 = frame(of: colRev.items[1], in: colRevResult)
        // Visually top-to-bottom: item 1 (topmost -> loses top 14), then item 0 (bottommost -> keeps bottom 12).
        // Both lose left(6) & right(10).
        #expect(cr1.minX - crBox.minX == 0 && cr1.minY - crBox.minY == 0)
        #expect(cr0.minX - crBox.minX == 0 && cr0.minY - crBox.minY == 34)
        #expect(crBox.height == 66)

        // 3. Wrapping (wrap & wrap-reverse): per-line main-start/end and first/last line cross-start/end.
        let wrapped = flexFixture(
            container: "display:flex; flex-wrap:wrap; width:100px; margin-trim:block inline",
            items: [
                "width:40px; height:20px; margin:6px 10px",
                "width:40px; height:20px; margin:6px 10px",
                "width:40px; height:20px; margin:6px 10px",
            ]
        )
        let wrappedResult = LayoutEngine.render(
            wrapped.document,
            css: wrapped.css,
            viewport: CGSize(width: 300, height: 200)
        )
        let wBox = frame(of: wrapped.container, in: wrappedResult)
        let wf = wrapped.items.map { frame(of: $0, in: wrappedResult) }
        // With inline trim, items 0 & 1 fit on line 1: (0+40+10) + (10+40+0) = 100.
        // Item 2 wraps to line 2 and loses both left & right margins and bottom margin.
        // Line 1 height = 0 + 20 + 6 = 26; Line 2 height = 6 + 20 + 0 = 26; total height = 52.
        #expect(wf[0].minX - wBox.minX == 0 && wf[0].minY - wBox.minY == 0)
        #expect(wf[1].minX - wBox.minX == 60 && wf[1].minY - wBox.minY == 0)
        #expect(wf[2].minX - wBox.minX == 0 && wf[2].minY - wBox.minY == 32)
        #expect(wBox.height == 52)

        let wrapRev = flexFixture(
            container: "display:flex; flex-wrap:wrap-reverse; width:100px; margin-trim:block-start",
            items: [
                "width:60px; height:20px; margin:10px 0",
                "width:60px; height:20px; margin:10px 0",
            ]
        )
        let wrapRevResult = LayoutEngine.render(
            wrapRev.document,
            css: wrapRev.css,
            viewport: CGSize(width: 300, height: 200)
        )
        let wrBox = frame(of: wrapRev.container, in: wrapRevResult)
        let wr0 = frame(of: wrapRev.items[0], in: wrapRevResult)
        let wr1 = frame(of: wrapRev.items[1], in: wrapRevResult)
        // Line 1 (item 1) is topmost under wrap-reverse so item 1 loses margin-top (10);
        // Line 0 (item 0) is bottommost and keeps both top and bottom margins.
        #expect(wr1.minY - wrBox.minY == 0)
        #expect(wr0.minY - wrBox.minY == 40)
        #expect(wrBox.height == 70)

        // 4. Auto margins are preserved while non-auto margins on trimmed edges become zero.
        let autoMargin = flexFixture(
            container: "display:flex; width:100px; height:60px; margin-trim:block inline",
            items: ["width:30px; height:20px; margin:auto 12px 10px auto"]
        )
        let autoResult = LayoutEngine.render(
            autoMargin.document,
            css: autoMargin.css,
            viewport: CGSize(width: 300, height: 200)
        )
        let aBox = frame(of: autoMargin.container, in: autoResult)
        let a0 = frame(of: autoMargin.items[0], in: autoResult)
        // margin-right(12) and margin-bottom(10) are trimmed to 0; margin-left:auto and margin-top:auto
        // push the item flush to the right-bottom corner (x = 70, y = 40).
        #expect(a0.minX - aBox.minX == 70)
        #expect(a0.minY - aBox.minY == 40)
    }

    @Test("RTL column flex containers reverse cross-axis alignment and multi-line column flow")
    func rtlColumnCrossAlignmentAndMultiLineFlow() {
        func frames(
            container: String,
            items: [String]
        ) -> [CGRect] {
            let fixture = flexFixture(container: container, items: items)
            let result = LayoutEngine.render(
                fixture.document,
                css: fixture.css,
                viewport: CGSize(width: 300, height: 200)
            )
            let origin = frame(of: fixture.container, in: result).origin
            return fixture.items.map {
                let rect = frame(of: $0, in: result)
                return CGRect(
                    x: rect.minX - origin.x,
                    y: rect.minY - origin.y,
                    width: rect.width,
                    height: rect.height
                )
            }
        }

        // 1. Single-line RTL column: cross-start is right, cross-end is left, main axis stays vertical.
        let singleBase = "display:flex; flex-direction:column; direction:rtl; width:200px; height:100px"
        let singleItems = [
            "width:60px; height:20px; align-self:flex-start",
            "width:60px; height:20px; align-self:flex-end",
            "width:60px; height:20px; align-self:start",
            "width:60px; height:20px; align-self:end",
            "width:60px; height:20px; align-self:left",
            "width:60px; height:20px; align-self:right",
            "width:60px; height:20px; align-self:center",
            "width:60px; height:20px; align-self:stretch",
            "width:60px; height:20px; direction:ltr; align-self:self-start",
            "width:60px; height:20px; direction:ltr; align-self:self-end",
        ]
        let single = frames(container: singleBase, items: singleItems)
        #expect(single.map(\.minX) == [140, 0, 140, 0, 0, 140, 70, 140, 0, 140])

        // Default stretch item with max-width aligns to cross-start (right in RTL).
        let clampedStretch = frames(
            container: "display:flex; flex-direction:column; direction:rtl; width:200px",
            items: ["max-width:50px; height:20px"]
        )
        #expect(clampedStretch[0].minX == 150 && clampedStretch[0].width == 50)

        // column-reverse in RTL: vertical main axis runs bottom-to-top, cross axis remains RTL.
        let colRev = frames(
            container:
                "display:flex; flex-direction:column-reverse; direction:rtl; width:200px; height:100px; align-items:flex-start",
            items: [
                "width:60px; height:20px",
                "width:40px; height:30px; align-self:flex-end",
            ]
        )
        #expect(colRev[0].minX == 140 && colRev[0].minY == 80)
        #expect(colRev[1].minX == 0 && colRev[1].minY == 50)

        // 2. Overflow with safe alignment pins the container writing-mode start edge (right for RTL).
        let overflowItem = ["width:140px; height:20px"]
        #expect(
            frames(
                container:
                    "display:flex; flex-direction:column; direction:rtl; width:100px; align-items:safe center",
                items: overflowItem
            )[0].minX == -40
        )
        #expect(
            frames(
                container:
                    "display:flex; flex-direction:column; direction:rtl; width:100px; align-items:safe left",
                items: overflowItem
            )[0].minX == -40
        )
        #expect(
            frames(
                container:
                    "display:flex; flex-direction:column; direction:rtl; width:100px; align-items:safe flex-end",
                items: overflowItem
            )[0].minX == -40
        )
        #expect(
            frames(
                container:
                    "display:flex; flex-direction:column; direction:rtl; width:100px; align-items:unsafe flex-end",
                items: overflowItem
            )[0].minX == 0
        )

        // 3. Multi-line wrapped RTL column: line 0 starts at right, line 1 wraps to the left.
        let wrapItems = [
            "width:30px; height:40px",
            "width:40px; height:40px",
        ]
        let wrapBase =
            "display:flex; flex-direction:column; flex-wrap:wrap; direction:rtl; width:200px; height:50px"
        #expect(
            frames(container: "\(wrapBase); align-content:flex-start", items: wrapItems).map(\.minX) == [
                170, 130,
            ]
        )
        #expect(
            frames(container: "\(wrapBase); align-content:flex-end", items: wrapItems).map(\.minX) == [40, 0]
        )
        #expect(
            frames(container: "\(wrapBase); align-content:start", items: wrapItems).map(\.minX) == [170, 130]
        )
        #expect(frames(container: "\(wrapBase); align-content:end", items: wrapItems).map(\.minX) == [40, 0])
        #expect(
            frames(container: "\(wrapBase); align-content:left", items: wrapItems).map(\.minX) == [40, 0]
        )
        #expect(
            frames(container: "\(wrapBase); align-content:right", items: wrapItems).map(\.minX) == [170, 130]
        )
        #expect(
            frames(container: "\(wrapBase); align-content:center", items: wrapItems).map(\.minX) == [105, 65]
        )
        #expect(
            frames(container: "\(wrapBase); align-content:space-between", items: wrapItems).map(\.minX)
                == [170, 0]
        )
        #expect(
            frames(container: "\(wrapBase); align-content:space-around", items: wrapItems).map(\.minX)
                == [137.5, 32.5]
        )
        #expect(
            frames(
                container:
                    "display:flex; flex-direction:column; flex-wrap:wrap; direction:rtl; width:190px; height:50px; align-content:space-evenly",
                items: wrapItems
            ).map(\.minX) == [120, 40]
        )

        // 4. Multi-line wrap-reverse in RTL: double reversal flows lines left-to-right;
        //    flex-start/flex-end follow reversed cross axis while start/end/left/right keep container/physical sides.
        let wrapRevBase =
            "display:flex; flex-direction:column; flex-wrap:wrap-reverse; direction:rtl; width:200px; height:50px"
        #expect(
            frames(container: "\(wrapRevBase); align-content:flex-start", items: wrapItems).map(\.minX)
                == [0, 30]
        )
        #expect(
            frames(container: "\(wrapRevBase); align-content:flex-end", items: wrapItems).map(\.minX)
                == [130, 160]
        )
        #expect(
            frames(container: "\(wrapRevBase); align-content:start", items: wrapItems).map(\.minX)
                == [130, 160]
        )
        #expect(
            frames(container: "\(wrapRevBase); align-content:end", items: wrapItems).map(\.minX)
                == [0, 30]
        )
        #expect(
            frames(container: "\(wrapRevBase); align-content:left", items: wrapItems).map(\.minX)
                == [0, 30]
        )
        #expect(
            frames(container: "\(wrapRevBase); align-content:right", items: wrapItems).map(\.minX)
                == [130, 160]
        )

        // Within a single wrap-reverse RTL line, flex-start aligns left while start aligns right.
        let wrapRevAlign = frames(
            container:
                "display:flex; flex-direction:column; flex-wrap:wrap-reverse; direction:rtl; width:200px; height:100px; align-content:stretch",
            items: [
                "width:60px; height:20px; align-self:flex-start",
                "width:60px; height:20px; align-self:flex-end",
                "width:60px; height:20px; align-self:start",
                "width:60px; height:20px; align-self:end",
            ]
        )
        #expect(wrapRevAlign.map(\.minX) == [0, 140, 140, 0])

        // 5. Overflowing multi-line RTL column with safe align-content pins lines to the right edge.
        let wideWrapItems = ["width:80px; height:40px", "width:60px; height:40px"]
        #expect(
            frames(
                container:
                    "display:flex; flex-direction:column; flex-wrap:wrap; direction:rtl; width:100px; height:50px; align-content:safe center",
                items: wideWrapItems
            ).map(\.minX) == [20, -40]
        )
        #expect(
            frames(
                container:
                    "display:flex; flex-direction:column; flex-wrap:wrap-reverse; direction:rtl; width:100px; height:50px; align-content:safe flex-start",
                items: wideWrapItems
            ).map(\.minX) == [-40, 40]
        )

        // 6. RTL wrapped column margin-trim: inline-start trims line 0's physical right margin.
        let trimWrap = frames(
            container:
                "display:flex; flex-direction:column; flex-wrap:wrap; direction:rtl; width:120px; height:50px; align-content:flex-start; margin-trim:inline-start",
            items: [
                "width:40px; height:40px; margin:0 10px",
                "width:40px; height:40px; margin:0 10px",
            ]
        )
        // Line 0 (rightmost) loses its right margin (10 -> 0), width = 10 + 40 + 0 = 50 -> line 0 at [70..120], item at x=80.
        // Line 1 keeps both margins, width = 10 + 40 + 10 = 60 -> line 1 at [10..70], item at x=20.
        #expect(trimWrap[0].minX == 80)
        #expect(trimWrap[1].minX == 20)
    }
}
