import CSS
import CoreGraphics
import CoreText
import DOM
import Foundation
import HTML
import Testing

@testable import Layout

@Suite("CSS and HTML table layout")
struct TableTests {
    @Test func intrinsicWidthsCollapseOnlyDiscardableSpaces() throws {
        let document = HTMLParser.parse(
            """
            <div>    <i></i>    </div>
            <div><b></b>    <b></b></div>
            <div><b></b> <b></b></div>
            <div style="white-space:pre">    <i></i></div>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                div { display:table; font:16px/20px monospace }
                i { display:block; width:5px }
                b { display:inline-block; width:10px }
                """,
            viewport: CGSize(width: 240, height: 160)
        )
        let widths = document.descendants.filter { $0.tag == "div" }.compactMap {
            result.frames[ObjectIdentifier($0)]?.width
        }
        try #require(widths.count == 4)
        #expect(widths[0] == 5)
        #expect(widths[1] == widths[2])
        #expect(widths[2] > 20)
        #expect(widths[3] > widths[0])
    }

    @Test("legacy column hints participate in fixed layout")
    func honorsColumnWidths() {
        let table = Node(
            tag: "table",
            attributes: ["width": "240", "cellspacing": "4", "style": "table-layout:fixed"]
        )
        let columns = Node(tag: "colgroup")
        columns.append(Node(tag: "col", attributes: ["width": "80"]))
        columns.append(Node(tag: "col"))
        table.append(columns)
        let row = Node(tag: "tr")
        let left = Node(tag: "td", data: "")
        left.append(Node(tag: "#text", data: "left"))
        let right = Node(tag: "td")
        right.append(Node(tag: "#text", data: "right"))
        row.append(left)
        row.append(right)
        table.append(row)

        let engine = makeEngine()
        let tableBox = engine.build(table)
        _ = engine.table(tableBox, width: 240)
        let rowBox = tableBox.children.last!
        let cells = rowBox.children
        #expect(rowBox.frame.origin == CGPoint(x: 4, y: 4))
        #expect(cells[0].frame.minX == 0)
        #expect(cells[0].frame.width >= 80)
        #expect(cells[1].frame.minX == cells[0].frame.maxX + 4)
        #expect(cells[0].frame.width + cells[1].frame.width + 3 * 4 == 240)
    }

    @Test(
        "Use the resolved content width once for percentage tracks",
        arguments: ["fixed", "auto"],
        [false, true]
    )
    func percentageTrackBudget(layout: String, collapse: Bool) throws {
        let document = HTMLParser.parse(
            """
            <table><tr><td rowspan="2" style="width:25%"></td><td></td><td></td></tr>
            <tr><td colspan="2"></td></tr></table>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:0 }
                table { width:50%; table-layout:\(layout); border-spacing:4px 3px; padding:4px;
                    \(collapse ? "border-collapse:collapse" : "border:2px solid") }
                td { padding:0; height:10px }
                """,
            viewport: CGSize(width: 400, height: 100)
        )
        let table = try #require(document.descendants.first { $0.tag == "table" })
        let cells = document.descendants.filter { $0.tag == "td" }.compactMap {
            result.frames[ObjectIdentifier($0)]
        }
        try #require(cells.count == 4)
        // Two 2px borders, two 4px padding edges and four 4px gutters leave 172px.
        let first =
            collapse ? CGRect(x: 0, y: 0, width: 50, height: 20) : CGRect(x: 10, y: 9, width: 43, height: 23)
        #expect(cells[0] == first)
        #expect(cells[3].minX == cells[1].minX)
        #expect(cells[3].maxX == cells[2].maxX)
        #expect(cells[3].maxX == 200 - first.minX)
        #expect(cells[3].maxY == first.maxY)
        #expect(result.frames[ObjectIdentifier(table)]?.height == first.maxY + first.minY)
    }

    @Test("colspan reserves adjacent columns and rowspan reserves later rows")
    func formsCellGrid() {
        let table = Node(tag: "table", attributes: ["width": "300", "cellspacing": "0"])
        let first = Node(tag: "tr")
        let spanRows = Node(tag: "td", attributes: ["rowspan": "2", "style": "height:80px"])
        spanRows.append(Node(tag: "#text", data: "a"))
        let spanColumns = Node(tag: "td", attributes: ["colspan": "2"])
        spanColumns.append(Node(tag: "#text", data: "wide"))
        first.append(spanRows)
        first.append(spanColumns)
        let second = Node(tag: "tr")
        let middle = Node(tag: "td")
        middle.append(Node(tag: "#text", data: "b"))
        let end = Node(tag: "td")
        end.append(Node(tag: "#text", data: "c"))
        second.append(middle)
        second.append(end)
        table.append(first)
        table.append(second)

        let engine = makeEngine()
        let tableBox = engine.build(table)
        _ = engine.table(tableBox, width: 300)
        let firstCells = tableBox.children[0].children
        let secondCells = tableBox.children[1].children
        #expect(firstCells[1].frame.width > firstCells[0].frame.width)
        #expect(secondCells[0].frame.minX == firstCells[0].frame.maxX)
        #expect(firstCells[0].frame.height >= 80)
        #expect(tableBox.children[1].frame.minY > tableBox.children[0].frame.minY)
    }

    @Test("The last column receives the layout units left by proportional shares", arguments: [1, 2])
    func fractionalColumnShares(items: Int) {
        let blocks = String(repeating: "<b></b>", count: items)
        let document = HTMLParser.parse(
            """
            <table><tr><td>\(blocks)</td><td>\(blocks)</td><td>\(blocks)</td></tr>
            <tr><td colspan="2"></td><td></td></tr></table>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:0 }
                table { width:101px; border-spacing:0 }
                td { padding:0 }
                b { display:inline-block; width:10px }
                td + td b { width:20px }
                td + td + td b { width:30px }
                """,
            viewport: CGSize(width: 180, height: 100)
        )
        let widths = document.descendants.filter { $0.tag == "td" }.compactMap {
            result.frames[ObjectIdentifier($0)]?.width
        }
        // Both growth beyond max-content and interpolation between intrinsic
        // sizes split 101px in a 1:2:3 ratio.
        let first = CGFloat(101 * 64 / 6) / 64
        let second = CGFloat(101 * 64 / 3) / 64
        let last = 101 - first - second
        #expect(widths == [first, second, last, first + second, last])
    }

    @Test("A spanning cell gives equal tracks the full intrinsic width", arguments: [80, 100])
    func fractionalColumnSpan(width: Int) {
        let document = HTMLParser.parse(
            """
            <table><tr><td colspan="3"><b></b></td></tr><tr><td></td><td></td><td></td></tr></table>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: "table {border-spacing:0} td {padding:0} b {display:block; width:\(width)px}",
            viewport: CGSize(width: 180, height: 100)
        )
        let widths = document.descendants.filter { $0.tag == "td" }.compactMap {
            result.frames[ObjectIdentifier($0)]?.width
        }
        let share = CGFloat(width * 64 / 3) / 64
        #expect(widths == [CGFloat(width), share, share, CGFloat(width) - 2 * share])
    }

    @Test(
        "Overlapping colspan chains resolve leftmost first regardless of row order",
        arguments: [false, true]
    )
    func overlappingColspanOrder(reversedRows: Bool) {
        let rowA = #"<tr><td></td><td colspan="2"><b style="width:100px"></b></td></tr>"#
        let rowB = #"<tr><td colspan="2"><b style="width:100px"></b></td><td></td></tr>"#
        let rows = reversedRows ? rowB + rowA : rowA + rowB
        let page = Rendering(
            """
            <table style="width:180px;border-spacing:2px">
            \(rows)
            <tr><td><b style="width:20px"></b></td><td><b style="width:20px"></b></td><td><b style="width:20px"></b></td></tr>
            </table>
            """
        )
        let bottomRow = page.frames("td").suffix(3).map { Double($0.width) }
        // In (span, startColumn) order, [0, 1] expands (20, 20) -> (49, 49), then [1, 2]
        // expands (49, 20) -> (69.59, 28.41), before distributing remaining width proportionally.
        #expect(bottomRow[0] > bottomRow[2] + 20)
        #expect(abs(bottomRow.reduce(0, +) - 172) < 0.05)
    }

    @Test("Overlapping rowspan cells direct excess height to shared rows with later span starts")
    func overlappingRowspanHeightDistribution() {
        let overlapping = Rendering(
            """
            <table style="border-collapse:collapse">
            <tr><td><b style="height:16px"></b></td><td rowspan="2"><b style="height:36px"></b></td></tr>
            <tr><td><b style="height:16px"></b></td><td rowspan="2"><b style="height:36px"></b></td></tr>
            <tr><td><b style="height:16px"></b></td></tr>
            </table>
            """
        )
        #expect(overlapping.frames("tr").map { Double($0.height) } == [16, 20, 16])

        let single = Rendering(
            """
            <table style="border-collapse:collapse">
            <tr><td><b style="height:16px"></b></td><td rowspan="2"><b style="height:36px"></b></td></tr>
            <tr><td><b style="height:16px"></b></td></tr>
            </table>
            """
        )
        #expect(single.frames("tr").map { Double($0.height) } == [18, 18])
    }

    @Test func rowSpanReservesCellsPastAThousandRows() {
        let table = Node(tag: "table", attributes: ["cellspacing": "0"])
        let first = Node(tag: "tr")
        first.append(Node(tag: "td", attributes: ["rowspan": "1001", "style": "width:20px"]))
        table.append(first)
        for _ in 1..<1000 { table.append(Node(tag: "tr")) }
        let lastRow = Node(tag: "tr")
        lastRow.append(Node(tag: "td"))
        table.append(lastRow)
        let engine = makeEngine()
        let tableBox = engine.build(table)
        _ = engine.table(tableBox, width: 100)
        #expect(
            tableBox.children.last?.children.first?.frame.minX
                == tableBox.children.first?.children.first?.frame.maxX
        )
    }

    @Test("header groups lead footer groups in the rendered grid")
    func ordersSections() throws {
        let document = HTMLParser.parse(
            """
            <table><tr><td><table>
            <tfoot><tr><td></td></tr></tfoot>
            <tbody><tr><td></td></tr><tr><td></td></tr></tbody>
            <thead><tr><td></td></tr></thead>
            </table></td></tr></table>
            """
        )
        let layout = LayoutEngine(
            document,
            css: """
                table { border-spacing:0; width:80px }
                table table { width:64px }
                td { padding:0; border:1px solid }
                table table td { height:12px }
                """,
            viewport: CGSize(width: 160, height: 120),
            images: [:],
            fonts: [:]
        )
        let clients = layout.clientBoxes(scroll: 0)
        func rect(_ tag: String) throws -> CGRect {
            let node = try #require(document.descendants.last { $0.tag == tag })
            return try #require(clients[ObjectIdentifier(node)]?.rects.first)
        }
        let grid = try rect("table")
        let header = try rect("thead")
        let body = try rect("tbody")
        let footer = try rect("tfoot")
        #expect(header.minY == grid.minY)
        #expect(header.maxY == body.minY)
        #expect(body.height == 28)
        #expect(body.maxY == footer.minY)
        #expect(footer.maxY == grid.maxY)
        #expect(header == (try rect("tr")))
        #expect(footer.width == grid.width)
    }

    @Test("Spanning table tracks paint through transparent cells and leave gaps clear", arguments: [0, 4])
    func trackBackgrounds(gap: Int) throws {
        let document = HTMLParser.parse(
            """
            <table><colgroup span="2"></colgroup><colgroup><col span="2"></colgroup>
            <tbody><tr><td></td><td colspan="2"></td><td></td></tr></tbody>
            <tbody><tr><td></td><td></td><td></td><td></td></tr></tbody></table>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                table { border-spacing:\(gap)px }
                colgroup, col { width:20px; background:red }
                col { background:blue }
                tbody + tbody { background:lime }
                td { padding:0; height:12px; background:transparent }
                """,
            viewport: CGSize(width: 160, height: 80)
        )
        func frames(_ tag: String) -> [CGRect] {
            document.descendants.filter { $0.tag == tag }.compactMap { result.frames[ObjectIdentifier($0)] }
        }
        let cells = frames("td")
        try #require(cells.count == 7)
        let inset = -CGFloat(gap)
        #expect(frames("table") == [cells[0].union(cells[6]).insetBy(dx: inset, dy: inset)])
        let groups = frames("colgroup")
        #expect(groups == [cells[0].union(cells[4]), cells[2].union(cells[5])])
        #expect(frames("col") == [cells[2].union(cells[5])])
        #expect(frames("tbody") == [cells[0].union(cells[2]), cells[3].union(cells[6])])
        func color(at point: CGPoint) -> SIMD4<Float>? {
            result.displayList.commands.reversed().compactMap { command in
                guard case .fill(let rect, let color, _) = command, rect.contains(point) else { return nil }
                return color
            }.first
        }
        #expect(color(at: CGPoint(x: cells[1].maxX - 1, y: cells[1].midY)) == SIMD4(1, 0, 0, 1))
        #expect(color(at: cells[2].origin) == SIMD4(0, 0, 1, 1))
        #expect(color(at: cells[6].origin) == SIMD4(0, 1, 0, 1))
        if gap > 0 {
            #expect(color(at: CGPoint(x: cells[0].maxX + 1, y: cells[0].midY)) == SIMD4(repeating: 1))
            #expect(color(at: CGPoint(x: cells[2].midX, y: cells[2].maxY + 1)) == SIMD4(repeating: 1))
        }
    }

    @Test("percentage cell widths consume available space without expanding auto tracks")
    func constrainsPercentageCells() {
        let table = Node(tag: "table", attributes: ["width": "300", "cellspacing": "0"])
        let row = Node(tag: "tr")
        let label = Node(tag: "td")
        label.append(Node(tag: "#text", data: "Menu"))
        let spacer = Node(tag: "td", attributes: ["width": "100%"])
        spacer.append(Node(tag: "#text", data: " "))
        row.append(label)
        row.append(spacer)
        table.append(row)

        let engine = makeEngine()
        let tableBox = engine.build(table)
        _ = engine.table(tableBox, width: 300)
        let cells = tableBox.children[0].children
        #expect(tableBox.children[0].frame.width == 300)
        #expect(cells[0].frame.width < 100)
        #expect(cells[1].frame.width < 300)
        #expect(cells[0].frame.width + cells[1].frame.width == 300)
    }

    @Test(
        "automatic table columns preserve an unwrapped cell's minimum width",
        arguments: [320.0, 520.0],
        [false, true]
    )
    func preservesUnwrappedMinimumWidth(width: Double, nonbreakingSpace: Bool) {
        let label = nonbreakingSpace ? "unbroken\u{a0}label" : "unbroken label"
        let table = Node(tag: "table", attributes: ["width": "\(width)", "cellspacing": "0"])
        let row = Node(tag: "tr")
        let fixedPhrase = Node(
            tag: "td",
            attributes: nonbreakingSpace ? [:] : ["style": "white-space: nowrap"]
        )
        fixedPhrase.append(Node(tag: "#text", data: label))
        let prose = Node(tag: "td")
        prose.append(Node(tag: "#text", data: String(repeating: "short words ", count: 24)))
        row.append(fixedPhrase)
        row.append(prose)
        table.append(row)

        let engine = makeEngine()
        let tableBox = engine.build(table)
        _ = engine.table(tableBox, width: width)
        let cells = tableBox.children[0].children
        let labelWidth = engine.textWidth(label, box: cells[0].children[0])

        #expect(cells[0].frame.width >= labelWidth)
        #expect(abs(cells[0].frame.width + cells[1].frame.width - width) < 0.001)
    }

    @Test(
        "automatic table columns distribute width between word and full-content measures",
        arguments: [(19, 1.0), (19, 2.0), (17, 1.25), (17, 1.2)]
    )
    func distributesAutomaticColumnsBetweenIntrinsicMeasures(size: Int, scale: Double) {
        let prefix = "alpha beta gamma delta "
        let prose = prefix + "epsilon zeta"
        let table = Node(
            tag: "table",
            attributes: ["cellspacing": "0", "style": "font:\(size)px/22px Menlo"]
        )
        let row = Node(tag: "tr")
        for text in [prose, "side"] {
            let cell = Node(tag: "td", attributes: ["style": "padding:0"])
            cell.append(Node(tag: "#text", data: text))
            row.append(cell)
        }
        table.append(row)

        let engine = makeEngine(scale: scale)
        let tableBox = engine.build(table)
        let cells = tableBox.children[0].children
        let units = CGFloat(64 * scale)
        func measure(_ text: String, in cell: Box) -> CGFloat {
            let advance = engine.textWidth(text, box: cell.children[0])
            return ceil(CGFloat(advance) * units)
        }
        let wordWidth = (measure(prefix + "epsilon", in: cells[0]) - measure(prefix, in: cells[0])) / units
        let fullWidth = measure(prose, in: cells[0]) / units
        let sideWidth = measure("side", in: cells[1]) / units

        _ = engine.table(tableBox, width: 1)
        #expect(cells[0].frame.width == wordWidth)
        #expect(cells[1].frame.minX == wordWidth)

        _ = engine.table(tableBox, width: 160)
        #expect(cells[0].frame.width > wordWidth)
        #expect(cells[0].frame.width < fullWidth)
        #expect(abs(cells[0].frame.width + cells[1].frame.width - 160) < 0.001)

        engine.layout(tableBox, width: 520)
        #expect(cells[0].frame.width == fullWidth)
        #expect(cells[1].frame.maxX == fullWidth + sideWidth)
    }

    @Test(
        "Cells keep 2px between them and center their content until attributes or styles say otherwise",
        arguments: [
            // The second cell is 50px high. The first one has 1px of padding around a 10px box.
            ("", "", "", 2, 20.0), ("cellspacing=0", "", "", 0, 20), ("cellspacing=5x", "", "", 5, 20),
            ("cellspacing=-1", "", "", 2, 20), ("cellspacing=6", "table { border-spacing:4px }", "", 4, 20),
            ("", "table { border-collapse:collapse }", "", 0, 20), ("", "", "valign=TOP", 2, 1),
            ("", "tr { vertical-align:bottom }", "", 2, 39), ("", "td { vertical-align:initial }", "", 2, 1),
            ("", "td { vertical-align:bottom }", "valign=top", 2, 39),
        ]
    )
    func defaultCells(table: String, css: String, row: String, spacing: Double, offset: Double) throws {
        let document = HTMLParser.parse(
            "<!doctype html><table \(table)><tr \(row)><td><b></b><td class=tall></table>"
        )
        let result = LayoutEngine.render(
            document,
            css: "body { margin:0 } b { display:block; height:10px } .tall { height:48px } " + css,
            viewport: CGSize(width: 200, height: 200)
        )
        let content = try #require(document.descendants.first { $0.tag == "b" })
        let frame = try #require(result.frames[ObjectIdentifier(content)])
        #expect(Double(frame.minY) == spacing + offset)
        #expect(Double(frame.minX) == spacing + 1)
    }

    @Test("Tables inherit the spacing in pixels, whatever their own font size")
    func inheritedSpacing() throws {
        let document = HTMLParser.parse("<!doctype html><div><p><b></b></p></div>")
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:0; font-size:10px } div { border-spacing:2em calc(1em + 1px) }
                p { display:table; font-size:30px; margin:0 } b { display:table-cell; width:5px; height:5px }
                """,
            viewport: CGSize(width: 200, height: 200)
        )
        let cell = try #require(document.descendants.first { $0.tag == "b" })
        let frame = try #require(result.frames[ObjectIdentifier(cell)])
        #expect(frame.origin == CGPoint(x: 20, y: 11))
    }

    @Test("vertical-align and legacy valign position cell content within a row")
    func alignsCellContentsVertically() {
        let table = Node(tag: "table", attributes: ["width": "200"])
        let row = Node(tag: "tr")
        let middle = Node(tag: "td", attributes: ["valign": "middle"])
        middle.append(Node(tag: "#text", data: "middle"))
        let bottom = Node(tag: "td", attributes: ["valign": "bottom"])
        bottom.append(Node(tag: "#text", data: "bottom"))
        let tall = Node(tag: "td")
        tall.append(Node(tag: "#text", data: "tall"))
        tall.append(Node(tag: "br"))
        tall.append(Node(tag: "#text", data: "row"))
        tall.append(Node(tag: "br"))
        tall.append(Node(tag: "#text", data: "content"))
        row.append(middle)
        row.append(bottom)
        row.append(tall)
        table.append(row)

        let engine = makeEngine()
        let tableBox = engine.build(table)
        _ = engine.table(tableBox, width: 200)
        let cells = tableBox.children[0].children
        let middleTextY = textOrigin(in: cells[0])
        let bottomTextY = textOrigin(in: cells[1])
        #expect(middleTextY > 0)
        #expect(bottomTextY > middleTextY)
    }

    @Test(
        "Table rows align text baselines and preserve padding above and below them",
        arguments: [240.0, 480.0]
    )
    func alignsCellBaselines(width: Double) {
        let table = Node(tag: "table", attributes: ["width": "\(width)"])
        let row = Node(tag: "tr", attributes: ["valign": "baseline"])
        let large = Node(tag: "td", attributes: ["style": "font-size:32px; padding-top:24px"])
        let small = Node(tag: "td", attributes: ["style": "font-size:12px; padding-bottom:80px"])
        large.append(Node(tag: "#text", data: "Large"))
        small.append(Node(tag: "#text", data: "small"))
        row.append(large)
        row.append(small)
        table.append(row)

        let engine = makeEngine()
        let box = engine.build(table)
        _ = engine.table(box, width: width)
        let cells = box.children[0].children
        let baseline = contentBaseline(in: cells[1])
        #expect(abs(contentBaseline(in: cells[0]) - baseline) < 0.001)
        #expect(
            Double(cells[1].frame.height) - baseline >= cells[1].padding.bottom
                + CTFontGetDescent(cells[1].font).rounded()
        )
        #expect(cells[0].frame.width > cells[1].frame.width * 2)
    }

    @Test("A percentage table width resolves after its flex item is sized", arguments: [320, 520])
    func cyclicTableWidth(width: Int) throws {
        let document = HTMLParser.parse(
            """
            <main>
                <div><table style="width:100%"><tr><td><b></b></td></tr></table></div>
                <div><table width="100%"><tr><td><b></b></td></tr></table></div>
            </main>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                main { display:flex; width:\(width)px }
                div { flex:0 1 50% }
                table { border-spacing:0 }
                td { padding:0 }
                b { display:block; width:24px; height:16px }
                """,
            viewport: CGSize(width: 600, height: 100)
        )
        let tables = document.descendants.filter { $0.tag == "table" }
        try #require(tables.count == 2)
        for table in tables {
            let rect = try #require(result.frames[ObjectIdentifier(table)])
            #expect(rect.width == CGFloat(width) / 2)
        }
    }

    @Test("Auto table tracks use a percentage-sized image's natural width", arguments: [320.0, 480.0])
    func measuresPercentageSizedReplacedContent(width: Double) throws {
        let image = try #require(
            CGContext(
                data: nil,
                width: 160,
                height: 40,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )?.makeImage()
        )
        func widths(_ style: String) throws -> (cell: Double, image: Double) {
            let document = HTMLParser.parse(
                """
                <!doctype html><table><tr><td><span><img src="sample"></span></td><td>word</td></tr></table>
                """
            )
            let layout = LayoutEngine.render(
                document,
                css: "table { width: 100% } td { padding: 0 } img { \(style) }",
                viewport: CGSize(width: width, height: 120),
                images: ["sample": image]
            )
            func measuredWidth(_ tag: String) throws -> Double {
                let node = try #require(document.descendants.first { $0.tag == tag })
                return try #require(layout.frames[ObjectIdentifier(node)]).width
            }
            return try (measuredWidth("td"), measuredWidth("img"))
        }

        let natural = try widths("")
        let percentage = try widths("width: 100%")
        #expect(natural.cell == percentage.cell)
        #expect(abs(percentage.image - percentage.cell) < 0.02)
    }

    @Test(
        "table fixup keeps cells, links and following blocks in flow",
        arguments: ["table", "block", "table-row", "inline", "table-row-group"]
    )
    func fixesUpTableDescendants(_ display: String) throws {
        let cells = """
            <a id="first" href="#one">left</a>
            <a id="second" href="#two">right</a>
            """
        let content = display == "table" || display == "table-row-group" ? "<div>\(cells)</div>" : cells
        let document = HTMLParser.parse(
            """
            <!doctype html><section>
                \(content)
            </section><p id="after">after</p>
            """
        )
        let css = """
            body { margin: 0 }
            section { display: \(display); width: 100%; border-spacing: 0 }
            div { display: table-row }
            a { display: table-cell; width: 80px }
            """
        let result = LayoutEngine.render(document, css: css, viewport: CGSize(width: 320, height: 120))
        let first = try #require(document.descendants.first { $0["id"] == "first" })
        let second = try #require(document.descendants.first { $0["id"] == "second" })
        let after = try #require(document.descendants.first { $0["id"] == "after" })
        let firstFrame = try #require(result.frames[ObjectIdentifier(first)])
        let secondFrame = try #require(result.frames[ObjectIdentifier(second)])
        let afterFrame = try #require(result.frames[ObjectIdentifier(after)])
        #expect(firstFrame.width >= 80)
        #expect(secondFrame.width > 0)
        #expect(secondFrame.minX == firstFrame.maxX)
        #expect(secondFrame.minY == firstFrame.minY)
        #expect(afterFrame.minY >= firstFrame.maxY)
        #expect(result.links.map(\.href) == ["#one", "#two"])
        #expect(result.links.allSatisfy { !$0.rect.isEmpty })
        #expect(firstFrame.width + secondFrame.width == (display == "table" ? 320 : 160))
    }

    @Test(
        "fixed table layout divides remaining width equally across unspecified columns",
        arguments: [
            (
                width: 900,
                firstRow: #"<td style="width:40%">a</td><td>b</td><td style="width:140px">c</td>"#,
                secondRow: "<td>d</td><td>e</td><td>f</td>",
                expected: [360.0, 400.0, 140.0]
            ),
            (
                width: 900,
                firstRow: #"<td style="width:140px">a</td><td>b</td><td>c</td>"#,
                secondRow: "<td>d</td><td>e</td><td>f</td>",
                expected: [140.0, 380.0, 380.0]
            ),
            (
                width: 500,
                firstRow: #"<td colspan="2" style="width:200px">a</td><td>b</td>"#,
                secondRow: "<td>c</td><td>d</td><td>e</td>",
                expected: [100.0, 100.0, 300.0]
            ),
            (
                width: 600,
                firstRow: #"<td style="width:100px">a</td><td style="width:200px">b</td>"#,
                secondRow: "<td>c</td><td>d</td>",
                expected: [200.0, 400.0]
            ),
            (
                width: 600,
                firstRow: #"<td style="width:0px">a</td><td style="width:0px">b</td>"#,
                secondRow: "<td>c</td><td>d</td>",
                expected: [300.0, 300.0]
            ),
            // A percentage leaves out the padding of its cell, 20% of 500 + 20.
            (
                width: 500,
                firstRow: #"<td style="width:20%;padding:0 10px">a</td><td>b</td><td>c</td>"#,
                secondRow: "<td>d</td><td>e</td><td>f</td>",
                expected: [120.0, 190.0, 190.0]
            ),
            (
                width: 500,
                firstRow:
                    #"<td style="width:20%;padding:0 10px;box-sizing:border-box">a</td><td>b</td><td>c</td>"#,
                secondRow: "<td>d</td><td>e</td><td>f</td>",
                expected: [100.0, 200.0, 200.0]
            ),
            // The sizes 30 + 40 and 30 grow to 300, and 120 + 60 and 120 shrink to 240.
            (
                width: 300,
                firstRow: #"<td style="width:10%;padding:0 20px">a</td><td style="width:10%">b</td>"#,
                secondRow: "<td>c</td><td>d</td>",
                expected: [210.0, 90.0]
            ),
            (
                width: 240,
                firstRow: #"<td style="width:50%;padding:0 30px">a</td><td style="width:50%">b</td>"#,
                secondRow: "<td>c</td><td>d</td>",
                expected: [144.0, 96.0]
            ),
            (
                width: 300,
                firstRow: #"<td style="width:80%">a</td><td style="width:80%">b</td><td>c</td>"#,
                secondRow: "<td>d</td><td>e</td><td>f</td>",
                expected: [150.0, 150.0, 0.0]
            ),
            // Padding does not push a cell out of its column.
            (
                width: 80,
                firstRow: "<td>a</td><td>b</td>",
                secondRow: #"<td style="padding:0 30px">c</td><td>d</td>"#,
                expected: [40.0, 40.0]
            ),
        ]
    )
    func fixedTableDistributesRemainingWidth(
        width: Int,
        firstRow: String,
        secondRow: String,
        expected: [Double]
    ) throws {
        let document = HTMLParser.parse(
            """
            <!doctype html><table><tr>\(firstRow)</tr><tr>\(secondRow)</tr></table>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin: 0 }
                table { table-layout: fixed; width: \(width)px; border-spacing: 0 }
                td { padding: 0 }
                """,
            viewport: CGSize(width: 1000, height: 120)
        )
        let rows = document.descendants.filter { $0.tag == "tr" }
        try #require(rows.count == 2)
        let secondCells = rows[1].children.filter { $0.tag == "td" }
        let widths = try secondCells.map { try #require(result.frames[ObjectIdentifier($0)]).width }
        #expect(widths == expected.map { CGFloat($0) })
    }

    /// The content of a cell is a 20px, 60px or 100px wide box, 10px high.
    private struct Rendering {
        static let css = """
            body, caption { margin:0 }
            body { line-height:0 }
            table { border-spacing:0 }
            td { padding:0 }
            b, i, u { display:inline-block; vertical-align:top; width:20px; height:10px }
            i { width:60px }
            u { width:100px }
            """
        let document: Node
        let layout: LayoutEngine
        let result: LayoutResult

        init(_ html: String, css: String = "", viewport: CGSize = CGSize(width: 400, height: 300)) {
            document = HTMLParser.parse("<!doctype html>" + html)
            layout = LayoutEngine(document, css: Self.css + css, viewport: viewport, images: [:], fonts: [:])
            result = layout.paint(scroll: 0)
        }

        func frames(_ tag: String) -> [CGRect] {
            document.descendants.filter { $0.tag == tag }.compactMap { result.frames[ObjectIdentifier($0)] }
        }

        func color(x: Double, y: Double) -> SIMD4<Float>? {
            result.displayList.commands.reversed().compactMap { command in
                guard case .fill(let rect, let color, _) = command, rect.contains(CGPoint(x: x, y: y))
                else { return nil }
                return color
            }.first
        }
    }

    @Test(
        "Automatic columns follow lengths, percentages and content",
        arguments: [
            // A length excludes the padding of its cell. The automatic column takes the rest.
            (#"width:300px"#, #"<tr><td style="width:40px;padding:0 10px"><td>"#, [60, 240]),
            ("width:300px", #"<tr><td width="50" style="padding:0 1px"><td>"#, [52, 248]),
            (
                "width:300px", #"<tr><td style="width:40px;padding:0 10px;box-sizing:border-box"><td>"#,
                [40, 260]
            ),
            // A spanning cell adds 200 - 80 = 120px in proportion to the content below it.
            ("", #"<tr><td colspan="2" style="width:200px"><tr><td><b></b><td><i></i>"#, [200, 50, 150]),
            // It adds everything to a column without a length.
            (
                "", #"<tr><td colspan="2" style="width:200px"><tr><td style="width:50px"><td><b></b>"#,
                [200, 50, 150]
            ),
            // Only columns with lengths: they grow in proportion.
            ("width:300px", #"<tr><td style="width:50px"><td style="width:100px">"#, [100, 200]),
            ("width:300px", #"<tr><td style="width:20%"><td style="width:40%">"#, [100, 200]),
            // The other half of the table has to hold 60px.
            ("", #"<tr><td style="width:50%"><b></b><td><i></i>"#, [60, 60]),
            (
                "width:300px",
                #"<tr><td><table><tr><td style="width:50%"><b></b><td><i></i></table>"#, [300, 60, 60]
            ),
            // Percentages over 100% in total have no effect.
            ("width:300px", #"<tr><td style="width:80%"><td style="width:80%"><td><b></b>"#, [224, 56, 20]),
            (
                "width:200px",
                #"<col style="width:36px"><col width="25%"><col><tr><td><td><td>"#, [36, 50, 114]
            ),
            ("", #"<colgroup width="60"><col><col style="width:30px"></colgroup><tr><td><td>"#, [60, 30]),
            // Content wraps in a column whose length comes from another cell.
            ("", #"<tr><td style="width:70px"><tr><td><b></b><b></b><b></b><b></b>"#, [70, 70]),
            // Columns where no cell starts have neither width nor spacing.
            ("width:100px;border-spacing:5px", #"<tr><td colspan="3">"#, [90]),
            // Lengths are not minimums, but the content is.
            ("width:100px", #"<tr><td style="width:150px"><td style="width:150px">"#, [50, 50]),
            ("width:100px", #"<tr><td><u></u><td><i></i>"#, [100, 60]),
            (
                "width:240px",
                #"<col width="80"><col width="160"><tr><td colspan="2"><u style="width:600px"></u>"#, [600]
            ),
            ("width:300px", #"<tr><td style="max-width:0;width:100%"><u></u><td><i></i>"#, [240, 60]),
        ] as [(String, String, [Double])]
    )
    func automaticColumnWidths(style: String, content: String, expected: [Double]) {
        let page = Rendering(#"<table style="\#(style)">\#(content)</table>"#)
        #expect(page.frames("td").map { Double($0.width) } == expected)
    }

    @Test("Percentage padding of a cell adds nothing to its column")
    func ignoresPercentagePaddingInColumns() {
        let page = Rendering(
            #"<table style="width:300px"><tr><td style="padding:0 10%"><b></b><td><b></b></table>"#
        )
        #expect(page.frames("td").map(\.width) == [150, 150])
        #expect(page.frames("b").map(\.minX) == [30, 150])
    }

    @Test(
        "Columns fill a width that the table gets from its limits or its container",
        arguments: [
            ("display:block", "min-width:300px"), ("display:flex", "flex:1"), ("display:grid", ""),
        ]
    )
    func columnsFillExternalWidth(container: String, table: String) {
        let page = Rendering(
            #"<div style="width:300px;\#(container)"><table style="\#(table)"><tr><td><b></b><td><b></b></table></div>"#
        )
        #expect(page.frames("table").map(\.width) == [300])
        #expect(page.frames("td").map(\.width) == [150, 150])
    }

    @Test("A table grows to its content and scrolls in a narrower container")
    func tableOverflowsItsContainer() throws {
        let page = Rendering(
            """
            <div style="width:100px;overflow:auto"><table style="width:100%;border:2px solid;padding:3px">
            <tr><td><u></u><td><i></i></table></div>
            """
        )
        #expect(page.frames("table").map(\.width) == [170])
        let scroller = try #require(page.document.descendants.first { $0.tag == "div" })
        #expect(page.layout.clientBoxes(scroll: 0)[ObjectIdentifier(scroller)]?.scrollSize.width == 170)
    }

    @Test(
        "Rows share the height of the table",
        arguments: [
            // The height of a row or cell is a minimum. A cell's height excludes its padding.
            ("", #"<tr style="height:30px"><td><b></b><tr style="height:5px"><td><b></b>"#, [30, 10]),
            (
                "", #"<tr><td style="height:50px;padding:5px"><tr><td height="20" style="padding:1px">"#,
                [60, 22]
            ),
            // Rows without a height grow in proportion to their content, before the others.
            ("height:120px", #"<tr><td><b></b><tr><td><b style="height:30px"></b>"#, [30, 90]),
            ("height:100px", #"<tr style="height:20px"><td><tr><td><b></b>"#, [20, 80]),
            ("height:100px", #"<tr style="height:20px"><td><tr style="height:30px"><td>"#, [40, 60]),
            ("height:200px", #"<tr style="height:25%"><td><tr><td><b></b>"#, [50, 150]),
            ("min-height:80px", "<tr><td><b></b><tr><td><b></b>", [40, 40]),
            ("height:100px;max-height:50px", "<tr><td><b></b>", [50]),
            // Bodies grow before headers and footers.
            (
                "height:100px", "<thead><tr><td><b></b><tfoot><tr><td><b></b><tbody><tr><td><b></b>",
                [10, 10, 80]
            ),
            ("", #"<tbody style="height:60px"><tr><td><b></b><tr><td><b></b>"#, [30, 30]),
            // A spanning cell ends with its section, and a span of zero fills it.
            (
                "",
                #"<tr><td rowspan="0"><b style="height:80px"></b><td><b></b><tr><td><b style="height:30px"></b>"#,
                [80, 20, 60]
            ),
            (
                "", #"<tbody><tr><td rowspan="3"><b></b><td><tbody><tr><td><b></b>"#,
                [10, 10, 10]
            ),
            // The 4px edges and gutters, 3px padding and 2px borders leave 100 - 12 - 10 = 78px.
            (
                "height:100px;border-spacing:4px;padding:3px;border:2px solid",
                "<tr><td><b></b><tr><td><b></b>", [39, 39]
            ),
        ] as [(String, String, [Double])]
    )
    func rowHeights(style: String, content: String, expected: [Double]) {
        let page = Rendering(#"<table style="\#(style)">\#(content)</table>"#)
        #expect(page.frames("td").map { Double($0.height) } == expected)
    }

    @Test(
        "Percentage heights resolve in a cell when it or its table has a height",
        arguments: [
            ("height:90px", "", "", 90), ("", "", "height:60px", 60), ("", "height:60px", "", 10),
            ("", "", "", 10),
        ] as [(String, String, String, Double)]
    )
    func percentageHeightInCell(table: String, row: String, cell: String, expected: Double) {
        let page = Rendering(
            #"""
            <table style="\#(table)"><tr style="\#(row)"><td style="\#(cell)">
            <div style="height:100%"><b></b></div></table>
            """#
        )
        #expect(page.frames("div").map { Double($0.height) } == [expected])
    }

    @Test(
        "A scroll container with a percentage height fits its cell",
        arguments: [
            ("", "height:50px", "overflow:auto", 50), ("height:50px", "", "overflow:auto", 50),
            // Other content sets the height of the row.
            ("", "height:50px", "overflow:hidden", 90), ("", "", "overflow:auto", 90),
        ] as [(String, String, String, Double)]
    )
    func fitsScrollerInCell(table: String, cell: String, scroller: String, expected: Double) {
        let page = Rendering(
            #"""
            <table style="\#(table)"><tr><td style="\#(cell)">
            <div style="height:100%;\#(scroller)"><p style="height:90px;margin:0"></div></table>
            """#
        )
        #expect(page.frames("div").map { Double($0.height) } == [expected])
        #expect(page.frames("table").map { Double($0.height) } == [expected])
    }

    // The main thread has the stack for this depth.
    @MainActor @Test("Nested tables with percentage heights do not multiply the work of layout")
    func nestsPercentageHeights() {
        // Two passes for each table inside the two passes of the table around it would never finish.
        let depth = 20
        let start = #"<table style="height:50px"><tr><td><div style="height:100%">"#
        let page = Rendering(
            String(repeating: start, count: depth) + "<p>"
                + String(repeating: "</div></table>", count: depth),
            css: "p { height:100%; margin:0 }"
        )
        #expect(page.frames("p").map(\.height) == [50])
    }

    @Test(
        "An absolutely positioned cell is a block with a size of its own",
        arguments: [
            ("width:40px;height:50px", CGSize(width: 40, height: 50)),
            ("width:40px;min-height:50px", CGSize(width: 40, height: 50)),
            ("width:100%;height:100%", CGSize(width: 200, height: 100)),
        ]
    )
    func sizesPositionedCells(style: String, size: CGSize) {
        let page = Rendering(
            #"""
            <div style="position:relative;width:200px;height:100px">
            <p style="display:table-cell;position:absolute;\#(style)"></p></div>
            <table><tr><td><b></b><td style="position:absolute;height:50px"><b></b><td><b></b></table>
            """#
        )
        #expect(page.frames("p").map(\.size) == [size])
        // It takes no part in the row either.
        #expect(page.frames("table") == [CGRect(x: 0, y: 100, width: 40, height: 10)])
    }

    @Test(
        "Cells align their content in the height of the row",
        arguments: [("top", 0), ("middle", 35), ("bottom", 70)]
    )
    func alignsContentOfTallCells(alignment: String, y: Double) {
        let cells = [
            #"<table><tr><td height="80" valign="\#(alignment)"><b></b></table>"#,
            #"<table style="height:80px"><tr><td style="vertical-align:\#(alignment)"><b></b></table>"#,
            """
            <div style="display:table;height:80px">
            <div style="display:table-cell;vertical-align:\(alignment)"><b></b></div></div>
            """,
        ]
        for cell in cells {
            #expect(Rendering(cell).frames("b").map { Double($0.minY) } == [y])
        }
        // Alignment uses the height that a percentage leaves.
        let half = #"<table><tr><td height="80" valign="\#(alignment)"><p></table>"#
        let page = Rendering(half, css: "p { margin:0; width:20px; height:50% }")
        #expect(page.frames("p") == [CGRect(x: 0, y: y * 4 / 7, width: 20, height: 40)])
    }

    @Test("Captions stack outside the grid box and take the width of the table")
    func placesCaptions() {
        let page = Rendering(
            """
            <table><caption><b></b></caption><caption id="low"><b></b><b></b></caption>
            <tr><td><b></b></table><p></p>
            """,
            css: """
                table { height:40px; border:2px solid; padding:3px; background:red }
                #low { caption-side:bottom }
                p { margin:0; height:1px }
                """
        )
        // The caption with two 20px boxes wraps to the 20 + 2 × (2 + 3) = 30px of the table.
        #expect(page.frames("table") == [CGRect(x: 0, y: 0, width: 30, height: 70)])
        #expect(
            page.frames("caption") == [
                CGRect(x: 0, y: 0, width: 30, height: 10), CGRect(x: 0, y: 50, width: 30, height: 20),
            ]
        )
        #expect(page.frames("td") == [CGRect(x: 5, y: 15, width: 20, height: 30)])
        #expect(page.frames("p").map(\.minY) == [70])
        let red = SIMD4<Float>(1, 0, 0, 1)
        #expect(page.color(x: 15, y: 9) != red)
        #expect(page.color(x: 15, y: 12) == red)
        #expect(page.color(x: 15, y: 47) == red)
        #expect(page.color(x: 15, y: 51) != red)
    }

    @Test("A caption widens the table to its longest word and inherits its side")
    func captionWidensTable() {
        let page = Rendering(
            #"<table style="caption-side:bottom"><caption><u></u></caption><tr><td><b></b></table>"#
        )
        #expect(page.frames("table") == [CGRect(x: 0, y: 0, width: 100, height: 20)])
        #expect(page.frames("td") == [CGRect(x: 0, y: 0, width: 100, height: 10)])
        #expect(page.frames("caption").map(\.minY) == [10])
    }

    private static let red = SIMD4<Float>(1, 0, 0, 1)
    private static let blue = SIMD4<Float>(0, 0, 1, 1)
    private static let collapse = "table { border-collapse:collapse } b { display:block }"

    @Test("Collapsed borders share each grid line, and cells keep half of it")
    func collapsedBordersShareLines() {
        let page = Rendering(
            "<table><tr><td><b></b><td><b></b><tr><td><b></b><td><b></b></table>",
            css: Self.collapse + "table { padding:9px } td { border:4px solid blue }"
        )
        // Two 20 + 4px cells and the outer halves of the table's edges.
        #expect(page.frames("table") == [CGRect(x: 0, y: 0, width: 52, height: 32)])
        #expect(
            page.frames("td") == [
                CGRect(x: 2, y: 2, width: 24, height: 14), CGRect(x: 26, y: 2, width: 24, height: 14),
                CGRect(x: 2, y: 16, width: 24, height: 14), CGRect(x: 26, y: 16, width: 24, height: 14),
            ]
        )
        // Every point of the lines belongs to exactly one fill.
        let fills = page.result.displayList.commands.compactMap { command -> CGRect? in
            guard case .fill(let rect, Self.blue, _) = command else { return nil }
            return rect
        }
        let area: CGFloat = fills.reduce(0) { $0 + $1.width * $1.height }
        let interior: CGFloat = 4 * 20 * 10
        #expect(area == 52 * 32 - interior)
        #expect(fills.reduce(CGRect.null) { $0.union($1) } == CGRect(x: 0, y: 0, width: 52, height: 32))
    }

    @Test(
        "Collapsed borders stay visible around parts of the table that paint later",
        arguments: [
            "tr { position:relative }", "tbody { position:relative }", "td { position:relative }",
            "tr { transform:translate(0) }",
            "tr { background:red } td { background:none; position:relative }",
        ]
    )
    func keepsBordersAboveLaterBackgrounds(css: String) {
        let page = Rendering(
            "<table><tr><td><b></b><td><b></b></table>",
            css: Self.collapse + "td { border:4px solid blue; background:red }" + css
        )
        // The lines cover 0 to 4, 24 to 28 and 48 to 52.
        for x in [1, 3, 25, 27, 49, 51] { #expect(page.color(x: Double(x), y: 9) == Self.blue) }
        #expect(page.color(x: 10, y: 9) == Self.red)
        #expect(page.color(x: 40, y: 9) == Self.red)
    }

    @Test("Collapsed borders paint above the backgrounds of cells and below their contents and outlines")
    func paintsCellContentsAboveBorders() throws {
        let page = Rendering(
            "<table><tr><td><p></p><b></b><td><b></b></table>",
            css: Self.collapse + """
                td { border:4px solid blue; background:lime; outline:1px solid red }
                p { float:left; width:10px; height:10px; margin:-2px; background:red }
                """
        )
        #expect(page.color(x: 3, y: 9) == Self.red)
        #expect(page.color(x: 1, y: 9) == Self.blue)
        #expect(page.color(x: 27, y: 9) == Self.blue)
        let commands = page.result.displayList.commands
        let lastLine = try #require(
            commands.lastIndex { if case .fill(_, Self.blue, _) = $0 { true } else { false } }
        )
        let firstOutline = try #require(
            commands.firstIndex { if case .stroke = $0 { true } else { false } }
        )
        #expect(lastLine < firstOutline)
    }

    @Test(
        "A table clips its grid box to its rounded corners, and not its captions",
        arguments: [
            // Collapsed borders lie half inside the content, so they are clipped too.
            ("border-collapse:collapse", CGRect(x: 0, y: 10, width: 50, height: 14), 4),
            ("border-collapse:separate", CGRect(x: 2, y: 12, width: 46, height: 10), 2),
        ] as [(String, CGRect, Float)]
    )
    func clipsTableGrid(style: String, area: CGRect, radius: Float) throws {
        let page = Rendering(
            #"""
            <table style="\#(style)"><caption><b></b></caption><tr><td><u></u></table>
            """#,
            css: """
                table { width:50px; table-layout:fixed; overflow:hidden; border:2px solid blue;
                        border-radius:4px; background:red }
                """
        )
        let commands = page.result.displayList.commands
        let clip = try #require(
            commands.firstIndex { if case .clip = $0 { true } else { false } }
        )
        guard case .clip(let rect, let radii) = commands[clip] else { return }
        #expect(rect == area)
        #expect(radii.x == SIMD4(repeating: radius))
        #expect(
            commands[..<clip].contains {
                if case .fill(CGRect(x: 0, y: 10, width: 50, height: 14), Self.red, let radii) = $0 {
                    radii.x == SIMD4(repeating: 4)
                } else {
                    false
                }
            }
        )
        func target(x: Double, y: Double) -> String? {
            let id = page.result.hitRegions.last { $0.contains(CGPoint(x: x, y: y)) }?.nodeID
            return page.document.descendants.first { ObjectIdentifier($0) == id }?.tag
        }
        #expect(target(x: 17, y: 5) == "b")
        #expect(target(x: 40, y: 17) == "u")
        #expect(target(x: 70, y: 17) != "u")
    }

    @Test("Only the visible part of a collapsed grid paints after scrolling")
    func scrollsCollapsedBorders() {
        let rows = String(repeating: "<tr><td><b></b>", count: 50)
        let page = Rendering(
            "<table>\(rows)</table>",
            css: Self.collapse + "td { border:4px solid blue }",
            viewport: CGSize(width: 100, height: 100)
        )
        let fills = page.layout.paint(scroll: 280).displayList.commands.compactMap { command -> CGRect? in
            guard case .fill(let rect, Self.blue, _) = command else { return nil }
            return rect
        }
        // The rows are 14px apart. The first line starts at the top edge of the viewport.
        #expect(fills.contains { $0.contains(CGPoint(x: 12, y: 0.5)) })
        #expect(!fills.contains { $0.contains(CGPoint(x: 12, y: 9)) })
        #expect(fills.contains { $0.contains(CGPoint(x: 1, y: 99)) })
        #expect(fills.count < 20)
    }

    @Test(
        "The strongest border wins a shared line",
        arguments: [
            // Wider borders win, then the style, then the inner element, then the left one.
            ("2px dotted red", "4px solid blue", blue), ("4px dotted red", "2px solid blue", red),
            ("4px solid red", "4px double blue", blue), ("4px dashed red", "4px solid blue", blue),
            ("4px dotted red", "4px dashed blue", blue), ("4px ridge red", "4px dotted blue", blue),
            ("4px outset red", "4px ridge blue", blue), ("4px groove red", "4px outset blue", blue),
            ("4px inset red", "4px groove blue", blue), ("4px solid red", "4px solid blue", red),
            ("none", "2px solid blue", blue), ("hidden", "4px solid blue", nil),
            ("4px solid red", "2px hidden blue", nil),
        ] as [(String, String, SIMD4<Float>?)]
    )
    func resolvesBorderConflicts(left: String, right: String, expected: SIMD4<Float>?) throws {
        let page = Rendering(
            #"<table><tr><td style="border-right:\#(left)"><b></b><td style="border-left:\#(right)"><b></b></table>"#,
            css: Self.collapse
        )
        let first = try #require(page.frames("td").first)
        let line = first.maxX
        // Sample the outer strip of the winning border so `double` gaps at the center are skipped
        // and 3D beveled styles (`groove`/`ridge`/`inset`/`outset`) match by winning hue.
        let halfWidth = max(0, first.width - 20)
        let color = page.color(x: line - max(0.5, halfWidth - 0.5), y: 0.5)
        let winner: SIMD4<Float>? = color.flatMap { c in
            c.x > c.z ? Self.red : c.z > c.x ? Self.blue : nil
        }
        #expect(winner == expected)
        if expected == nil { #expect(page.frames("td").map(\.width) == [20, 20]) }
    }

    @Test("Collapsed double, groove, ridge, inset, and outset borders paint distinct strips and shades")
    func paintsCollapsedBorderStyles() throws {
        let white = SIMD4<Float>(1, 1, 1, 1)
        let blueShades = borderShades(for: Self.blue)

        // 6px double: two 2px strips with a 2px transparent gap between them on both axes.
        let doublePage = Rendering(
            "<table><tr><td><b></b><td><b></b><tr><td><b></b><td><b></b></table>",
            css: Self.collapse + "td { border:6px double blue }"
        )
        let cells = doublePage.frames("td")
        let vLine = cells[0].maxX
        let hLine = cells[0].maxY
        #expect(doublePage.color(x: vLine - 2.5, y: 10) == Self.blue)
        #expect(doublePage.color(x: vLine, y: 10) == white)
        #expect(doublePage.color(x: vLine + 2.5, y: 10) == Self.blue)
        #expect(doublePage.color(x: 15, y: hLine - 2.5) == Self.blue)
        #expect(doublePage.color(x: 15, y: hLine) == white)
        #expect(doublePage.color(x: 15, y: hLine + 2.5) == Self.blue)

        // 2px double (< 3 device px) falls back to a solid fill without a gap.
        let thinDouble = Rendering(
            "<table><tr><td><b></b><td><b></b></table>",
            css: Self.collapse + "td { border:2px double blue }"
        )
        let thinLine = try #require(thinDouble.frames("td").first).maxX
        #expect(thinDouble.color(x: thinLine - 0.5, y: 5) == Self.blue)
        #expect(thinDouble.color(x: thinLine + 0.5, y: 5) == Self.blue)

        // 3D beveled styles: groove/outset have dark on top/left and light on bottom/right;
        // ridge/inset have light on top/left and dark on bottom/right (CSS 2.2 §17.6.3).
        for (style, startExpected, endExpected) in [
            ("groove", blueShades.dark, blueShades.light),
            ("outset", blueShades.dark, blueShades.light),
            ("ridge", blueShades.light, blueShades.dark),
            ("inset", blueShades.light, blueShades.dark),
        ] {
            let page = Rendering(
                "<table><tr><td><b></b><td><b></b><tr><td><b></b><td><b></b></table>",
                css: Self.collapse + "td { border:6px \(style) blue }"
            )
            let grid = page.frames("td")
            let x = grid[0].maxX
            let y = grid[0].maxY
            #expect(page.color(x: x - 1.5, y: 10) == startExpected)
            #expect(page.color(x: x + 1.5, y: 10) == endExpected)
            #expect(page.color(x: 15, y: y - 1.5) == startExpected)
            #expect(page.color(x: 15, y: y + 1.5) == endExpected)
            #expect(startExpected != Self.blue && endExpected != Self.blue && startExpected != endExpected)
        }

        // Black borders still produce distinct light and dark bevel halves.
        let blackShades = borderShades(for: SIMD4<Float>(0, 0, 0, 1))
        let blackGroove = Rendering(
            "<table><tr><td><b></b><td><b></b></table>",
            css: Self.collapse + "td { border:6px groove black }"
        )
        let bx = try #require(blackGroove.frames("td").first).maxX
        #expect(blackGroove.color(x: bx - 1.5, y: 5) == blackShades.dark)
        #expect(blackGroove.color(x: bx + 1.5, y: 5) == blackShades.light)
    }

    @Test("Rows, sections, columns and the table add their borders to the grid")
    func collapsesTrackBorders() {
        let page = Rendering(
            """
            <table><col><col style="border-left:4px solid blue"><tr><td><b></b><td><b></b>
            <tr><td style="border-bottom:hidden"><b></b><td><b></b></table>
            """,
            css: Self.collapse + "table { border-bottom:2px solid } tr { border-bottom:6px solid red }"
        )
        #expect(
            page.frames("td") == [
                CGRect(x: 0, y: 0, width: 22, height: 13), CGRect(x: 22, y: 0, width: 22, height: 13),
                CGRect(x: 0, y: 13, width: 22, height: 16), CGRect(x: 22, y: 13, width: 22, height: 16),
            ]
        )
        #expect(page.color(x: 10, y: 13) == Self.red)
        #expect(page.color(x: 22, y: 5) == Self.blue)
        // A hidden border removes the line under its own cell only.
        #expect(page.color(x: 10, y: 28) != Self.red)
        #expect(page.color(x: 40, y: 28) == Self.red)
        #expect(page.frames("table") == [CGRect(x: 0, y: 0, width: 44, height: 32)])
    }

    @Test("The table's borders take part without any columns, and hidden removes its outer lines")
    func collapsesTableBorders() {
        for (border, size) in [
            ("8px solid red", CGRect(x: 0, y: 0, width: 36, height: 26)),
            ("hidden", CGRect(x: 0, y: 0, width: 20, height: 10)),
        ] {
            let page = Rendering(
                "<table><tr><td><b></b></table>",
                css: Self.collapse + "table { border:\(border) } td { border:4px solid blue }"
            )
            #expect(page.frames("table") == [size])
            #expect(page.color(x: 0.5, y: 0.5) == (border == "hidden" ? SIMD4(repeating: 1) : Self.red))
        }
    }

    @Test("A spanning cell has no lines inside it and keeps half of its widest edge")
    func collapsesAroundSpans() {
        let page = Rendering(
            """
            <table><tr><td colspan="2"><b></b><tr><td style="border-top:8px solid red"><b></b><td><b></b></table>
            """,
            css: Self.collapse + "td { border:2px solid blue }"
        )
        #expect(page.frames("td").map(\.height) == [15, 15, 15])
        #expect(page.color(x: 23, y: 8) != Self.blue)
        #expect(page.color(x: 10, y: 14) == Self.red)
        #expect(page.color(x: 35, y: 16) == Self.blue)
        #expect(page.color(x: 35, y: 14) != Self.blue)
    }

    @Test(
        "Collapsed rows and row groups remove their height and spacing while keeping column widths",
        arguments: [0, 4]
    )
    func collapsesRowsAndRowGroups(gap: Int) throws {
        let page = Rendering(
            """
            <table>
              <tbody>
                <tr><td><b></b></td><td><b></b></td></tr>
                <tr class="gone"><td style="visibility:visible;background:red"><u></u></td><td><b></b></td></tr>
              </tbody>
              <tbody class="gone">
                <tr style="visibility:visible"><td style="background:red"><b></b></td><td><b></b></td></tr>
              </tbody>
              <tbody>
                <tr><td><b></b></td><td><b></b></td></tr>
              </tbody>
            </table>
            """,
            css: """
                table { border-spacing:\(gap)px }
                .gone { visibility:collapse }
                """
        )
        let rows = page.frames("tr")
        let bodies = page.frames("tbody")
        try #require(rows.count == 3)
        try #require(bodies.count == 3)
        #expect(bodies.map(\.height) == [10, 0, 10])
        #expect(rows[0].height == 10)
        #expect(rows[1].height == 0)
        #expect(rows[2].height == 10)
        #expect(rows[2].minY == rows[0].maxY + CGFloat(gap))
        // The collapsed row's 100px box still determines the first column's width.
        #expect(rows[0].width == 120 + CGFloat(gap))
        #expect(
            page.frames("table") == [
                CGRect(x: 0, y: 0, width: 120 + 3 * CGFloat(gap), height: 20 + 3 * CGFloat(gap))
            ]
        )
        #expect(page.color(x: 10, y: CGFloat(gap) + 10) != Self.red)
        let tds = page.document.descendants.filter { $0.tag == "td" }
        #expect(!page.result.hitRegions.contains { $0.nodeID == ObjectIdentifier(tds[2]) })
        #expect(!page.result.hitRegions.contains { $0.nodeID == ObjectIdentifier(tds[4]) })
    }

    @Test(
        "Collapsed columns and column groups shrink the table and hide cells originating inside them",
        arguments: [0, 4]
    )
    func collapsesColumnsAndColumnGroups(gap: Int) throws {
        let page = Rendering(
            """
            <table>
              <col>
              <col class="gone">
              <colgroup class="gone"><col style="visibility:visible;background:red"></colgroup>
              <col>
              <tr>
                <td><b></b></td>
                <td style="visibility:visible;background:red"><i></i></td>
                <td style="background:red"><b></b></td>
                <td><b></b></td>
              </tr>
            </table>
            """,
            css: """
                table { border-spacing:\(gap)px }
                .gone { visibility:collapse }
                """
        )
        let cells = page.frames("td")
        try #require(cells.count == 4)
        #expect(cells[0].width == 20)
        #expect(cells[1].width == 0)
        #expect(cells[2].width == 0)
        #expect(cells[3].width == 20)
        #expect(cells[3].minX == cells[0].maxX + CGFloat(gap))
        #expect(
            page.frames("table") == [
                CGRect(x: 0, y: 0, width: 40 + 3 * CGFloat(gap), height: 10 + 2 * CGFloat(gap))
            ]
        )
        #expect(page.color(x: cells[3].minX, y: cells[3].midY) != Self.red)
        let tds = page.document.descendants.filter { $0.tag == "td" }
        #expect(!page.result.hitRegions.contains { $0.nodeID == ObjectIdentifier(tds[1]) })
        #expect(!page.result.hitRegions.contains { $0.nodeID == ObjectIdentifier(tds[2]) })
        #expect(page.result.hitRegions.contains { $0.nodeID == ObjectIdentifier(tds[3]) })
    }

    @Test("Collapsing all rows or columns collapses the table and hides collapsed borders")
    func collapsesAllTracks() {
        let allRows = Rendering(
            "<table><tr class='gone'><td><b></b></td></tr></table>",
            css: Self.collapse
                + "table { border-spacing:4px } td { border:4px solid red } .gone { visibility:collapse }"
        )
        #expect(allRows.frames("table").map(\.height) == [0])
        #expect(
            !allRows.result.displayList.commands.contains {
                if case .fill(_, Self.red, _) = $0 { true } else { false }
            }
        )

        let allCols = Rendering(
            "<table><col class='gone'><tr><td><b></b></td></tr></table>",
            css: "table { border-spacing:4px } .gone { visibility:collapse }"
        )
        #expect(allCols.frames("table").map(\.width) == [0])

        let cellCollapse = Rendering(
            "<table><tr><td style='visibility:collapse'><b></b></td><td><b></b></td></tr></table>"
        )
        #expect(cellCollapse.frames("td").map(\.width) == [20, 20])
        #expect(cellCollapse.frames("table") == [CGRect(x: 0, y: 0, width: 40, height: 10)])
    }

    @Test("Spanning cells intersecting a collapsed row or column shrink and clip their contents")
    func clipsSpanningCellsAcrossCollapsedTracks() throws {
        let page = Rendering(
            """
            <table>
              <col><col style="visibility:collapse">
              <tr><td colspan="2" style="background:blue"><i style="background:red"></i></td></tr>
              <tr><td rowspan="2" style="background:blue"><b style="height:30px;background:red"></b></td><td><b></b></td></tr>
              <tr style="visibility:collapse"><td><b></b></td></tr>
            </table>
            """
        )
        let cells = page.frames("td")
        try #require(cells.count == 3)
        // Extra width (60 - 40) and height (30 - 20) split evenly across both tracks before collapse.
        #expect(cells[0].width == 30)
        #expect(cells[1].height == 15)
        // Content overflowing past the collapsed edge is clipped inside the cell.
        let clips = page.result.displayList.commands.compactMap { command -> CGRect? in
            guard case .clip(let rect, _) = command else { return nil }
            return rect
        }
        #expect(clips.contains(cells[0]))
        #expect(clips.contains(cells[1]))
    }

    @Test("Collapsed row borders do not leak into adjacent visible rows in border-collapse mode")
    func suppressesCollapsedRowBorders() {
        let lime = SIMD4<Float>(0, 1, 0, 1)
        let page = Rendering(
            """
            <table>
              <tr><td style="border-bottom:6px solid lime;border-left:hidden"><b></b></td></tr>
              <tr style="visibility:collapse"><td style="border:6px solid red"><b></b></td></tr>
              <tr><td style="border-top:2px solid blue;border-left:hidden"><b></b></td></tr>
            </table>
            """,
            css: Self.collapse + "table { border-left:8px solid red } td { border:2px solid blue }"
        )
        #expect(page.frames("tr").map(\.height) == [14, 0, 14])
        // The stronger 6px lime border from row 0 must beat row 2's 2px blue border, and the
        // collapsed row must not leak either its own red border or the table's hidden left border.
        #expect(page.color(x: 10, y: 14) == lime)
        // 20px content + 1px inner right border half + 1px outer right border half (0px left).
        #expect(page.frames("table").map(\.width) == [22])
        let hasRed = page.result.displayList.commands.contains {
            if case .fill(_, Self.red, _) = $0 { true } else { false }
        }
        #expect(!hasRed)
    }

    @Test("A colspan cell starting in a collapsed middle column aligns with the next visible column")
    func alignsColspanStartingInCollapsedColumn() throws {
        let page = Rendering(
            """
            <table>
              <col><col style="visibility:collapse"><col>
              <tr><td><b></b></td><td colspan="2"><b></b></td></tr>
              <tr><td><b></b></td><td><b></b></td><td><b></b></td></tr>
            </table>
            """,
            css: "table { border-spacing:4px }"
        )
        let cells = page.frames("td")
        try #require(cells.count == 5)
        // col 0 is at x=4..24, 4px gap, col 2 is at x=28..48.
        #expect(cells[1].width == 20)
        #expect(cells[1].minX == cells[4].minX)
        #expect(cells[1].minX == cells[0].maxX + 4)
    }

    @Test(
        "empty-cells: hide suppresses empty cell borders and backgrounds in separated-borders tables",
        arguments: ["hide", "show"]
    )
    func emptyCellsSeparated(mode: String) throws {
        let lime = SIMD4<Float>(0, 1, 0, 1)
        let page = Rendering(
            """
            <table>
              <col style="background:blue">
              <col style="background:blue">
              <tr>
                <td id="empty"></td>
                <td id="ws">   </td>
                <td id="abs" style="position:relative"><div style="position:absolute;top:2px;left:2px;width:4px;height:4px;background:blue"></div></td>
                <td id="nbsp">&nbsp;</td>
                <td id="pre" style="white-space:pre"> </td>
                <td id="elem"><span></span></td>
                <td id="flt"><div style="float:left;width:2px;height:2px"></div></td>
              </tr>
            </table>
            """,
            css: """
                table { border-collapse:separate; empty-cells:\(mode); background:lime }
                td { width:20px; height:20px; border:2px solid red; background:red }
                """
        )
        func frame(_ id: String) throws -> CGRect {
            let node = try #require(page.document.descendants.first { $0["id"] == id })
            return try #require(page.result.frames[ObjectIdentifier(node)])
        }
        for id in ["empty", "ws", "abs"] {
            let rect = try frame(id)
            #expect(rect.size == CGSize(width: 24, height: 24))
            let expected = mode == "hide" ? lime : Self.red
            #expect(page.color(x: rect.minX + 1, y: rect.midY) == expected)
            #expect(page.color(x: rect.maxX - 4, y: rect.midY) == expected)
        }
        // The absolutely positioned child inside an empty cell still paints.
        let abs = try frame("abs")
        #expect(page.color(x: abs.minX + 5, y: abs.minY + 5) == Self.blue)
        // Non-empty cells (nbsp, preserved space, empty in-flow element, float) keep borders & background.
        for id in ["nbsp", "pre", "elem", "flt"] {
            let rect = try frame(id)
            #expect(page.color(x: rect.minX + 1, y: rect.midY) == Self.red)
            #expect(page.color(x: rect.maxX - 4, y: rect.midY) == Self.red)
        }
    }

    @Test("empty-cells: hide has no effect with border-collapse: collapse")
    func emptyCellsIgnoredWhenCollapsed() throws {
        let page = Rendering(
            "<table><tr><td></td></tr></table>",
            css: Self.collapse
                + "table { empty-cells:hide; background:lime } td { width:20px; height:20px; border:2px solid blue; background:red }"
        )
        let cell = try #require(page.frames("td").first)
        #expect(page.color(x: cell.minX + 0.5, y: cell.midY) == Self.blue)
        #expect(page.color(x: cell.midX, y: cell.midY) == Self.red)
    }

    @Test("presentational frame and rules collapse table borders as specified")
    func frameAndRulesCollapsedBorders() throws {
        let page = Rendering(
            #"<table frame="hsides" rules="rows" border="2"><tr><td><b></b></td></tr><tr><td><b></b></td></tr></table>"#,
            css:
                "table { border-color: blue } tr { border-color: red } b { display:block; width:20px; height:10px }"
        )
        let table = try #require(page.frames("table").first)
        // Outer top and bottom borders render from frame="hsides" (blue, 2px); left edge is hidden.
        #expect(page.color(x: table.midX, y: table.minY + 0.5) == Self.blue)
        #expect(page.color(x: table.midX, y: table.maxY - 0.5) == Self.blue)
        #expect(page.color(x: table.minX + 0.5, y: table.midY) != Self.blue)
        // Horizontal rule between the two rows renders in red from tr.
        #expect(page.color(x: table.midX, y: table.midY) == Self.red)
    }

    @Test("RTL tables place column 0 at the right edge including colspans, cols, and collapsed borders")
    func rtlTableColumnOrdering() throws {
        // Single-column RTL table stays aligned at the left edge of its column box.
        let singleDoc = HTMLParser.parse("<table><tr><td id=a></td></tr></table>")
        let singleRes = LayoutEngine.render(
            singleDoc,
            css:
                "body{margin:0} table{direction:rtl;border-collapse:separate;border-spacing:0} td{width:40px;height:10px;padding:0}",
            viewport: CGSize(width: 200, height: 100)
        )
        let singleTable = try #require(singleDoc.descendants.first { $0.tag == "table" })
        let singleCell = try #require(singleDoc.descendants.first { $0["id"] == "a" })
        #expect(
            singleRes.frames[ObjectIdentifier(singleCell)]?.minX
                == singleRes.frames[ObjectIdentifier(singleTable)]?.minX
        )

        // Multi-column RTL table with asymmetric widths and border-spacing.
        let multiDoc = HTMLParser.parse(
            "<table><tr><td id=a></td><td id=b></td><td id=c></td></tr></table>"
        )
        let multiRes = LayoutEngine.render(
            multiDoc,
            css: """
                body{margin:0}
                table{direction:rtl;border-collapse:separate;border-spacing:4px 0}
                td{height:10px;padding:0}
                #a{width:30px} #b{width:50px} #c{width:20px}
                """,
            viewport: CGSize(width: 200, height: 100)
        )
        func frame(_ id: String, in doc: Node, res: LayoutResult) throws -> CGRect {
            let node = try #require(doc.descendants.first { $0["id"] == id })
            return try #require(res.frames[ObjectIdentifier(node)])
        }
        let fa = try frame("a", in: multiDoc, res: multiRes)
        let fb = try frame("b", in: multiDoc, res: multiRes)
        let fc = try frame("c", in: multiDoc, res: multiRes)
        #expect(fc.minX == 4 && fc.width == 20)
        #expect(fb.minX == 28 && fb.width == 50)
        #expect(fa.minX == 82 && fa.width == 30)

        // RTL colspan="2" at logical column 0 spans the two rightmost columns.
        let spanDoc = HTMLParser.parse(
            """
            <table>
              <tr><td id=s colspan=2></td><td id=r></td></tr>
              <tr><td id=c0></td><td id=c1></td><td id=c2></td></tr>
            </table>
            """
        )
        let spanRes = LayoutEngine.render(
            spanDoc,
            css: """
                body{margin:0}
                table{direction:rtl;border-collapse:separate;border-spacing:0}
                td{height:10px;padding:0}
                #c0{width:30px} #c1{width:50px} #c2{width:20px}
                """,
            viewport: CGSize(width: 200, height: 100)
        )
        let fs = try frame("s", in: spanDoc, res: spanRes)
        let fr = try frame("r", in: spanDoc, res: spanRes)
        let fc0 = try frame("c0", in: spanDoc, res: spanRes)
        let fc1 = try frame("c1", in: spanDoc, res: spanRes)
        let fc2 = try frame("c2", in: spanDoc, res: spanRes)
        #expect(fr.minX == 0 && fr.width == 20)
        #expect(fs.minX == 20 && fs.width == 80)
        #expect(fc2.minX == 0 && fc1.minX == 20 && fc0.minX == 70)

        // Partial <col> declaration targets logical column 0 (rightmost visual column).
        let colDoc = HTMLParser.parse(
            "<table><col style='width:80px'><tr><td id=a></td><td id=b></td></tr></table>"
        )
        let colRes = LayoutEngine.render(
            colDoc,
            css:
                "body{margin:0} table{direction:rtl;table-layout:fixed;width:120px;border-collapse:separate;border-spacing:0} td{height:10px;padding:0}",
            viewport: CGSize(width: 200, height: 100)
        )
        let ca = try frame("a", in: colDoc, res: colRes)
        let cb = try frame("b", in: colDoc, res: colRes)
        #expect(cb.minX == 0 && cb.width == 40)
        #expect(ca.minX == 40 && ca.width == 80)

        // Collapsed borders in RTL stay aligned with mirrored cells and ascending columnLines.
        let collapsed = Rendering(
            "<table><tr><td id=a><b></b></td><td id=b><b></b></td></tr></table>",
            css: """
                body{margin:0}
                table{direction:rtl;border-collapse:collapse}
                td{padding:0}
                #a{border-right:4px solid red;border-left:4px solid blue}
                b{display:block;width:30px;height:20px}
                """
        )
        let cells = collapsed.frames("td")
        let table = try #require(collapsed.frames("table").first)
        #expect(cells.count == 2)
        // Logical cell a is rightmost, cell b is leftmost.
        #expect(cells[0].minX > cells[1].minX)
        // Cell a's right border (red) paints at the table's outer right edge; its left border (blue)
        // paints along the divider between b and a.
        #expect(collapsed.color(x: table.maxX - 1, y: table.midY) == Self.red)
        #expect(collapsed.color(x: (cells[1].maxX + cells[0].minX) / 2, y: table.midY) == Self.blue)
    }

    private func makeEngine(scale: Double = 1) -> Engine {
        Engine(
            viewport: CGSize(width: 400, height: 300),
            sheet: StyleSheet(author: "", userAgent: userAgentCSS, viewportWidth: 400),
            images: [:],
            fonts: FontBook(fonts: [:]),
            scale: scale
        )
    }

    private func textOrigin(in box: Box) -> Double {
        for command in box.lines {
            if case .text(_, _, _, let origin, _) = command { return origin.y + box.flowOffsetY }
        }
        return 0
    }
    private func contentBaseline(in box: Box) -> Double {
        textOrigin(in: box) + box.border.top + box.padding.top
    }
}
