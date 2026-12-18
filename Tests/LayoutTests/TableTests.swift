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
        let table = Node(tag: "table", attributes: ["width": "240", "cellspacing": "4"])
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
        let cells = tableBox.children.last!.children
        #expect(cells[0].frame.minX == 0)
        #expect(cells[0].frame.width >= 80)
        #expect(cells[1].frame.minX == cells[0].frame.maxX + 4)
        #expect(cells[0].frame.width + cells[1].frame.width + 4 == 240)
    }

    @Test("colspan reserves adjacent columns and rowspan reserves later rows")
    func formsCellGrid() {
        let table = Node(tag: "table", attributes: ["width": "300"])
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

    @Test func rowSpanReservesCellsPastAThousandRows() {
        let table = Node(tag: "table")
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

    @Test("complete column map prevents a spanning cell from widening a legacy table")
    func preservesDeclaredTrackWidth() {
        let table = Node(tag: "table", attributes: ["width": "240"])
        let columns = Node(tag: "colgroup")
        columns.append(Node(tag: "col", attributes: ["width": "80"]))
        columns.append(Node(tag: "col", attributes: ["width": "160"]))
        let row = Node(tag: "tr")
        let cell = Node(tag: "td", attributes: ["colspan": "2"])
        cell.append(Node(tag: "#text", data: String(repeating: "unbreakable", count: 40)))
        row.append(cell)
        table.append(columns)
        table.append(row)

        let engine = makeEngine()
        let tableBox = engine.build(table)
        _ = engine.table(tableBox, width: 240)
        #expect(tableBox.children[1].frame.width == 240)
        #expect(tableBox.children[1].children[0].frame.width == 240)
    }

    @Test("header groups lead footer groups in the rendered grid")
    func ordersSections() {
        let table = Node(tag: "table")
        let footer = Node(tag: "tfoot")
        let footerRow = Node(tag: "tr")
        footerRow.append(Node(tag: "td", data: ""))
        footer.append(footerRow)
        let header = Node(tag: "thead")
        let headerRow = Node(tag: "tr")
        headerRow.append(Node(tag: "th", data: ""))
        header.append(headerRow)
        table.append(footer)
        table.append(header)
        let engine = makeEngine()
        let tableBox = engine.build(table)
        _ = engine.table(tableBox, width: 100)
        #expect(headerRowBox(in: tableBox).frame.minY == 0)
        #expect(footerRowBox(in: tableBox).frame.minY > 0)
    }

    @Test("percentage cell widths consume available space without expanding auto tracks")
    func constrainsPercentageCells() {
        let table = Node(tag: "table", attributes: ["width": "300"])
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
        let table = Node(tag: "table", attributes: ["width": "\(width)"])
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
        let table = Node(tag: "table", attributes: ["style": "font:\(size)px/22px Menlo"])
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

        _ = engine.table(tableBox, width: 520)
        #expect(cells[0].frame.width == fullWidth)
        #expect(cells[1].frame.maxX == fullWidth + sideWidth)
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
        let row = Node(tag: "tr")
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

    private func makeEngine(scale: Double = 1) -> Engine {
        Engine(
            viewport: CGSize(width: 400, height: 300),
            sheet: StyleSheet(author: "", userAgent: userAgentCSS, viewportWidth: 400),
            images: [:],
            fonts: FontBook(fonts: [:]),
            scale: scale
        )
    }

    private func headerRowBox(in table: Box) -> Box { table.children[1].children[0] }
    private func footerRowBox(in table: Box) -> Box { table.children[0].children[0] }
    private func textOrigin(in box: Box) -> Double {
        for command in box.lines {
            if case .text(_, _, _, let origin, _) = command { return origin.y }
        }
        return 0
    }
    private func contentBaseline(in box: Box) -> Double {
        textOrigin(in: box) + box.border.top + box.padding.top
    }
}
