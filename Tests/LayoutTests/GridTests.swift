import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("CSS Grid layout")
struct GridTests {
    @Test("grid ignores preserved whitespace-only anonymous items")
    func ignoresPreservedWhitespaceOnlyItems() throws {
        let document = HTMLParser.parse("<code><span>A</span>\n\t<span>B</span>\n\n<span>C</span>D</code>")
        let result = LayoutEngine.render(
            document,
            css: "body{margin:0}code{display:grid;white-space:pre;font:10px/10px Menlo}",
            viewport: CGSize(width: 100, height: 100)
        )
        let code = try #require(document.descendants.first { $0.tag == "code" })

        #expect(result.frames[ObjectIdentifier(code)]?.height == 40)
    }

    @Test("grid order controls automatic placement while retaining source nodes")
    func ordersAutomaticItems() throws {
        let document = HTMLParser.parse("<main><i id='later'></i><b id='earlier'></b></main>")
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin: 0 }
                main { display: grid; grid-template-columns: 40px 40px }
                #later { order: 2; height: 10px }
                #earlier { order: 1; height: 10px }
                """,
            viewport: CGSize(width: 80, height: 40)
        )
        let later = try #require(document.descendants.first { $0["id"] == "later" })
        let earlier = try #require(document.descendants.first { $0["id"] == "earlier" })

        #expect(result.frames[ObjectIdentifier(earlier)]?.minX == 0)
        #expect(result.frames[ObjectIdentifier(later)]?.minX == 40)
    }

    @Test func placesItemsBeyondTheFirstSeveralThousandTracks() {
        let engine = makeEngine()
        let grid = box(
            "div",
            style: ["display": "grid", "grid-template-columns": "repeat(4200, 1px)"],
            engine: engine
        )
        let item = box("div", style: ["grid-column": "4200"], engine: engine, parent: grid)
        grid.children = [item]
        _ = engine.grid(grid, width: 4200, height: nil)
        #expect(item.frame.minX == 4199)
        grid.children = (0..<4200).map { _ in box("div", engine: engine, parent: grid) }
        _ = engine.grid(grid, width: 4200, height: nil)
        #expect(grid.children.last?.frame.minX == 4199)
    }

    @Test("fixed and flexible columns share the available inline space")
    func sizesFlexibleTracks() {
        let engine = makeEngine()
        let grid = box(
            "div",
            style: [
                "display": "grid", "grid-template-columns": "100px 1fr", "column-gap": "10px",
            ],
            engine: engine
        )
        let first = box("div", engine: engine, parent: grid)
        let second = box("div", engine: engine, parent: grid)
        grid.children = [first, second]

        _ = engine.grid(grid, width: 310, height: nil)

        #expect(first.frame.minX == 0)
        #expect(first.frame.width == 100)
        #expect(second.frame.minX == 110)
        #expect(second.frame.width == 200)
    }

    @Test("Intrinsic grids share one fraction across columns", arguments: [false, true])
    func intrinsicFractions(inFlex: Bool) {
        let document = HTMLParser.parse(
            """
            <main><div style="grid-template-columns:repeat(3,minmax(0,1fr))"><b></b><b></b><b></b></div></main>
            <main><div style="grid-template-columns:1fr 2fr"><b></b><b></b></div></main>
            <main><div style="grid-template-columns:36px 1fr 2fr"><b style="grid-column:2 / 4;width:102px"></b></div></main>
            <main><div style="grid-template-columns:repeat(3,1fr);width:204px"><b></b><b></b><b></b></div></main>
            <main><div style="grid-template-columns:12px 20px"><b></b><b></b></div></main>
            <main><div style="grid-template-columns:auto auto 1fr">
                <b style="grid-column:2/4;width:80px"></b><b style="grid-column:1/3;width:60px"></b>
            </div></main>
            <main><div style="grid-template-columns:minmax(auto,20px) 1fr">
                <b style="width:auto"><i style="display:block;width:36px"></i></b><b></b>
            </div></main>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                main { display:\(inFlex ? "flex" : "block") }
                div { display:grid; column-gap:12px; width:\(inFlex ? "auto" : "max-content") }
                b { width:24px; height:10px }
                b+b { width:48px }
                b+b+b { width:16px }
                """,
            viewport: CGSize(width: 360, height: 140)
        )
        let widths = document.descendants.filter { $0.tag == "div" }.compactMap {
            result.frames[ObjectIdentifier($0)]?.width
        }
        #expect(widths == [168, 84, 150, 204, 44, 116, 80])
    }

    @Test(
        "percentage tracks resolve against the container before gaps",
        arguments: [200.0, 320.0],
        ["50%", "minmax(50%, 1fr)"]
    )
    func percentageTracksIncludeGaps(width: Double, column: String) {
        let engine = makeEngine()
        let grid = box(
            "div",
            style: [
                "display": "grid", "grid-template-columns": "\(column) 50%", "column-gap": "10px",
            ],
            engine: engine
        )
        let first = box("div", engine: engine, parent: grid)
        let second = box("div", engine: engine, parent: grid)
        grid.children = [first, second]

        _ = engine.grid(grid, width: width, height: nil)

        #expect(Double(first.frame.width) == width / 2)
        #expect(Double(second.frame.minX) == width / 2 + 10)
        #expect(Double(second.frame.width) == width / 2)
    }

    @Test("grid-area places items by line numbers and by area names")
    func gridAreaPlacement() {
        let document = HTMLParser.parse(
            """
            <div><b class="second"></b><b class="first"></b></div>
            <div class="named"><b class="side"></b><b class="foot"></b><b class="main"></b></div>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                div { display:grid; grid-template-columns:30px 50px; grid-auto-rows:10px; width:80px }
                .first { grid-area:1/1 }
                .second { grid-row-start:2; grid-area:1/2 }
                .named { grid-template-areas:"main side" "foot foot" }
                .side { grid-area:side }
                .foot { grid-row:foot; grid-column:foot-start/foot-end }
                .main { grid-column:main; grid-row:main }
                """,
            viewport: CGSize(width: 200, height: 100)
        )
        func frame(_ name: String) -> CGRect? {
            guard let node = document.descendants.first(where: { $0.attributes["class"] == name }),
                let frame = result.frames[ObjectIdentifier(node)],
                let parent = node.parent.flatMap({ result.frames[ObjectIdentifier($0)] })
            else { return nil }
            return frame.offsetBy(dx: -parent.minX, dy: -parent.minY)
        }
        #expect(frame("first") == CGRect(x: 0, y: 0, width: 30, height: 10))
        #expect(frame("second") == CGRect(x: 30, y: 0, width: 50, height: 10))
        #expect(frame("main") == CGRect(x: 0, y: 0, width: 30, height: 10))
        #expect(frame("side") == CGRect(x: 30, y: 0, width: 50, height: 10))
        #expect(frame("foot") == CGRect(x: 0, y: 10, width: 80, height: 10))
    }

    @Test(
        "Area rows are strings with either quote character",
        arguments: [
            #"'main side' 'foot foot'"#,
            #""main side"'foot foot'"#,
            #"'main side' /* 'x' "y" */ 'foot foot'"#,
            #"'m\61in side' 'foot foot'"#,
        ]
    )
    func gridAreaStrings(areas: String) {
        let engine = makeEngine()
        let grid = box(
            "div",
            style: [
                "display": "grid", "grid-template-columns": "25% 1fr", "grid-auto-rows": "10px",
                "grid-template-areas": areas,
            ],
            engine: engine
        )
        let children = ["side", "foot", "main"].map {
            box("div", style: ["grid-area": $0], engine: engine, parent: grid)
        }
        grid.children = children

        _ = engine.grid(grid, width: 80, height: nil)

        #expect(
            children.map(\.frame) == [
                CGRect(x: 20, y: 0, width: 60, height: 10),
                CGRect(x: 0, y: 10, width: 80, height: 10),
                CGRect(x: 0, y: 0, width: 20, height: 10),
            ]
        )
    }

    @Test("automatic placement fills explicit columns before implicit rows")
    func automaticPlacementCreatesRows() {
        let engine = makeEngine()
        let grid = box(
            "div",
            style: [
                "display": "grid", "grid-template-columns": "50px 50px", "grid-auto-rows": "20px",
                "gap": "5px",
            ],
            engine: engine
        )
        let children = (0..<3).map { _ in box("div", engine: engine, parent: grid) }
        grid.children = children

        _ = engine.grid(grid, width: 105, height: nil)

        #expect(children[0].frame.origin == .zero)
        #expect(children[1].frame.minX == 55)
        #expect(children[1].frame.minY == 0)
        #expect(children[2].frame.minX == 0)
        #expect(children[2].frame.minY == 25)
    }

    @Test("automatic placement continues across implicit rows")
    func automaticPlacementContinuesAcrossImplicitRows() {
        let engine = makeEngine()
        let grid = box(
            "div",
            style: [
                "display": "grid", "grid-template-columns": "repeat(3, 16px)",
                "grid-auto-rows": "16px",
            ],
            engine: engine
        )
        let children = (0..<7).map { _ in box("div", engine: engine, parent: grid) }
        grid.children = children

        let height = engine.grid(grid, width: 48, height: nil)

        #expect(
            children.map { $0.frame.origin } == [
                CGPoint(x: 0, y: 0), CGPoint(x: 16, y: 0), CGPoint(x: 32, y: 0),
                CGPoint(x: 0, y: 16), CGPoint(x: 16, y: 16), CGPoint(x: 32, y: 16),
                CGPoint(x: 0, y: 32),
            ]
        )
        #expect(height == 48)
    }

    @Test("automatic placement sees explicit cells regardless of source order")
    func automaticPlacementSeesExplicitCellsRegardlessOfSourceOrder() {
        let engine = makeEngine()
        let grid = box(
            "div",
            style: [
                "display": "grid", "grid-template-columns": "repeat(3, 16px)",
                "grid-auto-rows": "16px",
            ],
            engine: engine
        )
        let first = box("div", engine: engine, parent: grid)
        let fixed = box(
            "div",
            style: ["grid-column": "3", "grid-row": "1"],
            engine: engine,
            parent: grid
        )
        let next = box("div", engine: engine, parent: grid)
        let last = box("div", engine: engine, parent: grid)
        grid.children = [first, next, fixed, last]

        _ = engine.grid(grid, width: 48, height: nil)

        #expect(first.frame.origin == CGPoint(x: 0, y: 0))
        #expect(fixed.frame.origin == CGPoint(x: 32, y: 0))
        #expect(next.frame.origin == CGPoint(x: 16, y: 0))
        #expect(last.frame.origin == CGPoint(x: 0, y: 16))
    }

    @Test("dense placement fills an earlier hole but sparse placement preserves order")
    func densePlacementBackfillsHoles() {
        func origins(flow: String) -> [CGPoint] {
            let engine = makeEngine()
            let grid = box(
                "div",
                style: [
                    "display": "grid", "grid-template-columns": "repeat(3, 16px)",
                    "grid-auto-rows": "16px", "grid-auto-flow": flow,
                ],
                engine: engine
            )
            let first = box("div", style: ["grid-column": "span 2"], engine: engine, parent: grid)
            let second = box("div", style: ["grid-column": "span 2"], engine: engine, parent: grid)
            let third = box("div", engine: engine, parent: grid)
            grid.children = [first, second, third]
            _ = engine.grid(grid, width: 48, height: nil)
            return grid.children.map(\.frame.origin)
        }

        #expect(
            origins(flow: "row") == [
                CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 16), CGPoint(x: 32, y: 16),
            ]
        )
        #expect(
            origins(flow: "row dense") == [
                CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 16), CGPoint(x: 32, y: 0),
            ]
        )

        func columnOrigins(flow: String) -> [CGPoint] {
            let engine = makeEngine()
            let grid = box(
                "div",
                style: [
                    "display": "grid", "grid-template-columns": "16px",
                    "grid-template-rows": "repeat(3, 16px)", "grid-auto-flow": flow,
                ],
                engine: engine
            )
            let first = box("div", style: ["grid-row": "span 2"], engine: engine, parent: grid)
            let second = box("div", style: ["grid-row": "span 2"], engine: engine, parent: grid)
            let third = box("div", engine: engine, parent: grid)
            grid.children = [first, second, third]
            _ = engine.grid(grid, width: 32, height: 48)
            return grid.children.map(\.frame.origin)
        }

        #expect(
            columnOrigins(flow: "column") == [
                CGPoint(x: 0, y: 0), CGPoint(x: 16, y: 0), CGPoint(x: 16, y: 32),
            ]
        )
        #expect(
            columnOrigins(flow: "column dense") == [
                CGPoint(x: 0, y: 0), CGPoint(x: 16, y: 0), CGPoint(x: 0, y: 32),
            ]
        )
    }

    @Test("column auto-flow creates implicit columns after filling rows")
    func columnFlowCreatesImplicitColumns() {
        let engine = makeEngine()
        let grid = box(
            "div",
            style: [
                "display": "grid", "grid-template-columns": "16px", "grid-template-rows": "16px 16px",
                "grid-auto-flow": "column",
            ],
            engine: engine
        )
        let children = (0..<3).map { _ in box("div", engine: engine, parent: grid) }
        grid.children = children

        _ = engine.grid(grid, width: 48, height: nil)

        #expect(
            children.map(\.frame.origin) == [
                CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 16), CGPoint(x: 16, y: 0),
            ]
        )
    }

    @Test("column auto-flow sees a later explicit cell before placing automatic items")
    func columnFlowSeesLaterExplicitCell() {
        let engine = makeEngine()
        let grid = box(
            "div",
            style: [
                "display": "grid", "grid-template-columns": "16px 16px",
                "grid-template-rows": "16px 16px", "grid-auto-flow": "column",
            ],
            engine: engine
        )
        let first = box("div", engine: engine, parent: grid)
        let second = box("div", engine: engine, parent: grid)
        let fixed = box(
            "div",
            style: ["grid-column": "1", "grid-row": "2"],
            engine: engine,
            parent: grid
        )
        grid.children = [first, second, fixed]

        _ = engine.grid(grid, width: 32, height: 32)

        #expect(first.frame.origin == CGPoint(x: 0, y: 0))
        #expect(second.frame.origin == CGPoint(x: 16, y: 0))
        #expect(fixed.frame.origin == CGPoint(x: 0, y: 16))
    }

    @Test("spans reserve all selected tracks", arguments: ["1 / span 2", "1 / -2", "-2 / 1", "span 2 / -2"])
    func honorsSpanningPlacement(_ lines: String) {
        let engine = makeEngine()
        let grid = box(
            "div",
            style: [
                "display": "grid", "grid-template-columns": "repeat(3, 40px)", "column-gap": "2px",
                "grid-auto-rows": "20px",
            ],
            engine: engine
        )
        let span = box("div", style: ["grid-column": lines], engine: engine, parent: grid)
        let next = box("div", engine: engine, parent: grid)
        grid.children = [span, next]

        _ = engine.grid(grid, width: 124, height: nil)

        #expect(span.frame.width == 82)
        #expect(next.frame.minX == 84)
        #expect(next.frame.minY == 0)
    }

    @Test("negative grid lines resolve against the original explicit tracks")
    func resolvesNegativeLinesBeforeImplicitTracks() {
        let engine = makeEngine()
        let grid = box(
            "div",
            style: [
                "display": "grid", "grid-template-columns": "20px 20px", "grid-template-rows": "20px 20px",
            ],
            engine: engine
        )
        let implicit = box(
            "div",
            style: ["grid-column": "4 / 5", "grid-row": "1"],
            engine: engine,
            parent: grid
        )
        let explicit = box(
            "div",
            style: ["grid-column": "1 / -1", "grid-row": "2 / -1"],
            engine: engine,
            parent: grid
        )
        grid.children = [implicit, explicit]

        _ = engine.grid(grid, width: 80, height: 40)

        #expect(implicit.frame == CGRect(x: 60, y: 0, width: 20, height: 20))
        #expect(explicit.frame == CGRect(x: 0, y: 20, width: 40, height: 20))
    }

    @Test("a definite column range places on an automatic row")
    func placesColumnRangeOnAutomaticRow() {
        let engine = makeEngine()
        let grid = box(
            "div",
            style: [
                "display": "grid", "grid-template-columns": "200px 1fr", "gap": "10px",
            ],
            engine: engine
        )
        let first = box("div", style: ["height": "20px"], engine: engine, parent: grid)
        let second = box("div", engine: engine, parent: grid)
        let span = box(
            "div",
            style: ["grid-column": "1 / -1", "height": "20px"],
            engine: engine,
            parent: grid
        )
        grid.children = [first, second, span]

        _ = engine.grid(grid, width: 370, height: nil)

        #expect(span.frame == CGRect(x: 0, y: 30, width: 370, height: 20))
    }

    @Test("a lone grid line defaults to one track")
    func placesRangeFromOneLine() {
        let engine = makeEngine()
        let grid = box(
            "div",
            style: [
                "display": "grid", "grid-template-columns": "repeat(3, 20px)", "grid-auto-rows": "15px",
            ],
            engine: engine
        )
        let item = box(
            "div",
            style: ["grid-column-end": "-1", "grid-row-start": "2"],
            engine: engine,
            parent: grid
        )
        grid.children = [item]
        _ = engine.grid(grid, width: 60, height: nil)
        #expect(item.frame == CGRect(x: 40, y: 15, width: 20, height: 15))
    }

    @Test("negative lines can add tracks before the explicit grid")
    func createsLeadingImplicitTracksForNegativeLines() {
        let engine = makeEngine()
        let grid = box(
            "div",
            style: [
                "display": "grid", "grid-template-columns": "20px 20px", "grid-template-rows": "20px",
                "grid-auto-columns": "12px",
            ],
            engine: engine
        )
        let before = box("div", style: ["grid-column": "-4 / -3"], engine: engine, parent: grid)
        let firstExplicit = box("div", style: ["grid-column": "1 / 2"], engine: engine, parent: grid)
        grid.children = [before, firstExplicit]

        _ = engine.grid(grid, width: 60, height: nil)

        #expect(before.frame == CGRect(x: 0, y: 0, width: 12, height: 20))
        #expect(firstExplicit.frame == CGRect(x: 12, y: 0, width: 20, height: 20))
    }

    @Test("repeat and minmax are expanded before flexible space distributes")
    func expandsTrackSyntax() {
        let engine = makeEngine()
        let grid = box(
            "div",
            style: [
                "display": "grid", "grid-template-columns": "repeat(2, minmax(0, 1fr))", "column-gap": "8px",
            ],
            engine: engine
        )
        let left = box("div", engine: engine, parent: grid)
        let right = box("div", engine: engine, parent: grid)
        grid.children = [left, right]

        _ = engine.grid(grid, width: 208, height: nil)

        #expect(left.frame.width == 100)
        #expect(right.frame.minX == 108)
        #expect(right.frame.width == 100)
    }

    @Test(
        "auto-fill uses a nested grid's available width and its column gap",
        arguments: [162.0, 166.0, 181.0]
    )
    func autoFillUsesNestedContentWidth(width: Double) throws {
        let document = HTMLParser.parse("<main><b></b><section><i></i><i></i><i></i></section></main>")
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin: 0 }
                main { display: grid; grid-template-columns: 24px \(width)px }
                section { display: grid; grid-template-columns: repeat(auto-fill, minmax(50px, 1fr)); gap: 8px }
                i { height: 12px }
                """,
            viewport: CGSize(width: 400, height: 300)
        )
        let items = try document.descendants.filter { $0.tag == "i" }.map {
            try #require(result.frames[ObjectIdentifier($0)])
        }
        let fitsThree = width >= 166
        let trackWidth = fitsThree ? (width - 16) / 3 : (width - 8) / 2

        #expect(Double(items[0].width) == trackWidth)
        #expect(Double(items[1].minX) == 24 + trackWidth + 8)
        #expect(Double(items[fitsThree ? 2 : 1].maxX) == 24 + width)
        #expect(items[2].minY == (fitsThree ? 0 : 20))
    }

    @Test(
        "repeat sizing counts a group's fixed maxima, surrounding tracks and every intervening gap",
        arguments: [169.0, 170.0]
    )
    func autoRepeatIncludesSurroundingTracks(width: Double) {
        let engine = makeEngine()
        let grid = box(
            "div",
            style: [
                "display": "grid",
                "grid-template-columns": "20px repeat(auto-fill, minmax(30px, 45px) 10px) 15px",
                "column-gap": "5px",
            ],
            engine: engine
        )
        let last = box("div", style: ["grid-column": "-2 / -1"], engine: engine, parent: grid)
        grid.children = [last]

        _ = engine.grid(grid, width: width, height: nil)

        #expect(last.frame.minX == (width == 169 ? 90 : 155))
        #expect(last.frame.width == 15)
    }

    @Test(
        "auto-fit collapses empty repeated tracks while auto-fill preserves them",
        arguments: ["auto-fill", "auto-fit"],
        [false, true]
    )
    func autoFitCollapsesEmptyTracks(repetition: String, separated: Bool) {
        let engine = makeEngine()
        let grid = box(
            "div",
            style: [
                "display": "grid", "grid-template-columns": "repeat(\(repetition), minmax(50px, 1fr))",
                "column-gap": "8px",
            ],
            engine: engine
        )
        let first = box("div", engine: engine, parent: grid)
        let last = box(
            "div",
            style: separated ? ["grid-column": "-2 / -1"] : [:],
            engine: engine,
            parent: grid
        )
        grid.children = [first, last]

        _ = engine.grid(grid, width: 181, height: nil)

        let autoFit = repetition == "auto-fit"
        #expect(first.frame.width == (autoFit ? 86.5 : 55))
        #expect(last.frame.minX == (autoFit ? 94.5 : separated ? 126 : 63))
        #expect(last.frame.width == first.frame.width)
    }

    @Test("a flexible track at its minimum leaves the remaining space to the other fractions")
    func freezesFlexibleTrackAtMinimum() {
        let engine = makeEngine()
        let grid = box(
            "div",
            style: [
                "display": "grid",
                "grid-template-columns": "minmax(90px, 1fr) minmax(10px, 1fr) minmax(20px, 2fr)",
                "column-gap": "15px",
            ],
            engine: engine
        )
        let items = (0..<3).map { _ in box("div", engine: engine, parent: grid) }
        grid.children = items

        _ = engine.grid(grid, width: 225, height: nil)

        #expect(items.map { $0.frame.width } == [90, 35, 70])
        #expect(items.map { $0.frame.minX } == [0, 105, 155])
    }

    @Test("minified adjacent functional tracks retain both tracks and grow finite maxima")
    func tokenizesAdjacentFunctions() {
        let engine = makeEngine()
        let grid = box(
            "div",
            style: [
                "display": "grid", "grid-template-columns": "minmax(0,1fr)minmax(15rem,20rem)",
            ],
            engine: engine
        )
        let fluid = box("div", engine: engine, parent: grid)
        let constrained = box("div", engine: engine, parent: grid)
        grid.children = [fluid, constrained]

        _ = engine.grid(grid, width: 360, height: nil)

        #expect(fluid.frame.width == 40)
        #expect(constrained.frame.minX == 40)
        #expect(constrained.frame.width == 320)
    }

    @Test("Item alignment of the container applies when self alignment is automatic")
    func honorsItemAlignment() {
        let engine = makeEngine()
        let grid = box(
            "div",
            style: [
                "display": "grid", "grid-template-columns": "100px", "grid-template-rows": "100px",
                "align-items": "center", "justify-items": "center",
            ],
            engine: engine
        )
        let child = box("div", style: ["width": "20px", "height": "20px"], engine: engine, parent: grid)
        grid.children = [child]

        _ = engine.grid(grid, width: 100, height: 100)

        #expect(child.frame.origin == CGPoint(x: 40, y: 40))
        #expect(child.frame.size == CGSize(width: 20, height: 20))
    }

    @Test(
        "Grid items with natural ratios keep them and percentage-capped images let items fit the cell",
        arguments: [60.0, 90.0]
    )
    func replacedItems(column: Double) throws {
        let image = try #require(
            CGContext(
                data: nil,
                width: 200,
                height: 100,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )?.makeImage()
        )
        let document = HTMLParser.parse(
            #"<main><img class="ratio" src="sample"><div class="fit"><img src="sample" width="200" height="100"></div></main>"#
        )
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:0 }
                main { display:grid; grid-template-columns:\(column)px \(column)px; grid-template-rows:10px }
                img { max-width:100%; height:auto; display:block }
                .fit { justify-self:center }
                """,
            viewport: CGSize(width: 300, height: 200),
            images: ["sample": image]
        )
        func frame(_ node: Node?) throws -> CGRect {
            try #require(node.flatMap { result.frames[ObjectIdentifier($0)] })
        }
        let images = document.descendants.filter { $0.tag == "img" }
        // `normal` alignment does not stretch a ratio-bearing item to the 10px row.
        #expect(try frame(images.first) == CGRect(x: 0, y: 0, width: column, height: column / 2))
        // The image's percentage maximum makes its min-content contribution zero.
        let fit = try frame(document.descendants.first { $0.attributes["class"] == "fit" })
        #expect(fit.minX == column && fit.width == column)
        #expect(try frame(images.last).width == column)
    }

    @Test("Non-stretched grid items fit content in measured and fixed rows", arguments: ["auto", "28px"])
    func fitsInlineSize(row: String) {
        let engine = makeEngine()
        let grid = box(
            "main",
            style: [
                "display": "grid", "grid-template-columns": "140px", "grid-auto-rows": row,
                "justify-items": "end",
            ],
            engine: engine
        )
        func item(_ style: ComputedStyle, content: String = "49px") -> Box {
            let item = box("div", style: style, engine: engine, parent: grid)
            item.children = [
                box(
                    "div",
                    style: ["display": "block", "width": content, "height": "15px"],
                    engine: engine,
                    parent: item
                )
            ]
            return item
        }
        let end = item([:])
        let start = item(["justify-self": "start"])
        let center = item(["justify-self": "center", "margin-left": "4px", "margin-right": "10px"])
        let stretch = item(["justify-self": "stretch"])
        let minimum = item(["min-width": "60px"])
        let maximum = item(["max-width": "40px"])
        let overflow = item([:], content: "150px")
        grid.children = [end, start, center, stretch, minimum, maximum, overflow]

        _ = engine.grid(grid, width: 140, height: nil)

        #expect(end.frame.minX == 91 && end.frame.width == 49)
        #expect(start.frame.minX == 0 && start.frame.width == 49)
        #expect(center.frame.minX == 42.5 && center.frame.width == 49)
        #expect(stretch.frame.width == 140)
        #expect(minimum.frame.minX == 80 && minimum.frame.width == 60)
        #expect(maximum.frame.minX == 100 && maximum.frame.width == 40)
        #expect(overflow.frame.minX == -10 && overflow.frame.width == 150)
    }

    @Test("stretch fills only the automatic dimension of each item on resize")
    func stretchesAutomaticDimensions() throws {
        let document = HTMLParser.parse("<main><div></div><section></section></main>")
        let engine = LayoutEngine(
            document,
            css: """
                body { margin: 0 }
                main { display: grid; grid-template-columns: 1fr 1fr; grid-template-rows: 80px }
                div { --unit: 110px; width: calc(var(--unit) * 1.3); margin: 4px }
                section { height: 50%; margin: 10%; padding: 2px; box-sizing: border-box }
                """,
            viewport: CGSize(width: 450, height: 180),
            images: [:],
            fonts: [:]
        )
        let first = try #require(document.descendants.first { $0.tag == "div" })
        let second = try #require(document.descendants.first { $0.tag == "section" })
        for column in [225.0, 160.0] {
            engine.resize(to: CGSize(width: column * 2, height: 180))
            let frames = engine.paint(scroll: 0).frames
            let margin = column / 10
            #expect(frames[ObjectIdentifier(first)] == CGRect(x: 4, y: 4, width: 143, height: 72))
            #expect(
                frames[ObjectIdentifier(second)]
                    == CGRect(x: column + margin, y: margin, width: column - 2 * margin, height: 40)
            )
        }
    }

    @Test("stretch respects size limits and measures automatic rows at the preferred width")
    func measuresConstrainedItems() {
        let engine = makeEngine()
        let grid = box(
            "div",
            style: ["display": "grid", "grid-template-columns": "120px 120px"],
            engine: engine
        )
        let first = box("div", style: ["width": "80px", "aspect-ratio": "2"], engine: engine, parent: grid)
        let second = box(
            "div",
            style: ["min-width": "125%", "max-height": "75%"],
            engine: engine,
            parent: grid
        )
        grid.children = [first, second]

        let height = engine.grid(grid, width: 240, height: nil)

        #expect(height == 40)
        #expect(first.frame.size == CGSize(width: 80, height: 40))
        #expect(second.frame.size == CGSize(width: 150, height: 30))
    }

    @Test("normal content alignment stretches automatic tracks before percentages resolve")
    func stretchesAutomaticTrackForPercentageItem() {
        let engine = makeEngine()
        let grid = box(
            "div",
            style: ["display": "grid", "align-items": "center", "justify-items": "center"],
            engine: engine
        )
        let child = box("div", style: ["width": "34%", "height": "20px"], engine: engine, parent: grid)
        grid.children = [child]

        _ = engine.grid(grid, width: 100, height: 100)

        #expect(child.frame.origin == CGPoint(x: 33, y: 40))
        #expect(child.frame.size == CGSize(width: 34, height: 20))
    }

    @Test("grid tracks resolve rem units against the document root font size")
    func gridTracksUseRootFontSize() {
        let engine = makeEngine()
        let root = box("html", style: ["font-size": "20px"], engine: engine)
        let grid = box(
            "div",
            style: ["display": "grid", "font-size": "12px", "grid-template-columns": "2rem 3em"],
            engine: engine,
            parent: root
        )
        let first = box("div", style: ["height": "10px"], engine: engine, parent: grid)
        let second = box("div", style: ["height": "10px"], engine: engine, parent: grid)
        grid.children = [first, second]

        _ = engine.grid(grid, width: 200, height: nil)

        #expect(first.frame.width == 40)
        #expect(second.frame.width == 36)
    }

    @Test("indefinite-height grids size flexible rows from item contributions")
    func indefiniteFlexibleRowTracks() throws {
        let document = HTMLParser.parse(
            """
            <section id="matrix">
                <div id="labels"><i>A</i><i>B</i><i>C</i><i>D</i></div>
                <div id="cells">
                    <span></span><span></span><span></span><span></span>
                    <span></span><span></span><span></span><span></span>
                    <span></span><span></span><span></span><span></span>
                </div>
            </section>
            <article id="open"><div class="inner"><p></p></div></article>
            <article id="closed"><div class="inner"><p></p></div></article>
            <div id="weighted"><b style="height:20px"></b><b style="height:60px"></b></div>
            <div id="spanned"><b style="grid-row:2/4;height:100px"></b></div>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin: 0 }
                #matrix { display: grid; grid-template-columns: 20px minmax(0, 1fr); column-gap: 4px; width: 120px }
                #labels { display: grid; grid-template-rows: repeat(4, minmax(0, 1fr)); row-gap: 4px }
                #cells {
                    display: grid; grid-auto-flow: column;
                    grid-template-rows: repeat(4, minmax(0, 1fr));
                    grid-template-columns: repeat(3, minmax(0, 1fr));
                    gap: 4px;
                }
                #cells span { aspect-ratio: 1 }
                #open { display: grid; grid-template-rows: 1fr }
                #closed { display: grid; grid-template-rows: 0fr }
                .inner { min-height: 0; overflow: hidden }
                .inner p { margin: 0; height: 64px }
                #weighted { display: grid; grid-template-rows: 1fr 2fr; row-gap: 10px }
                #spanned { display: grid; grid-template-rows: 20px 1fr 2fr; row-gap: 10px }
                """,
            viewport: CGSize(width: 200, height: 600)
        )
        func frame(_ id: String) throws -> CGRect {
            let node = try #require(document.descendants.first { $0["id"] == id })
            return try #require(result.frames[ObjectIdentifier(node)])
        }

        // #cells width = 120 - 20 - 4 = 96; 3 columns with 4px gaps => (96 - 8) / 3 = 29.333...
        // 4 square rows with 4px gaps => 4 * (88/3) + 12 = 129.333...
        let expectedCell = 88.0 / 3.0
        let expectedMatrixHeight = 4 * expectedCell + 12
        #expect(abs(try frame("cells").height - expectedMatrixHeight) < 0.01)
        #expect(abs(try frame("labels").height - expectedMatrixHeight) < 0.01)
        let firstCell = try #require(
            document.descendants.first { $0.tag == "span" }
                .flatMap { result.frames[ObjectIdentifier($0)] }
        )
        #expect(abs(firstCell.width - expectedCell) < 0.01)
        #expect(abs(firstCell.height - expectedCell) < 0.01)

        #expect(try frame("open").height == 64)
        #expect(try frame("closed").height == 0)
        // 1fr row has 20px item, 2fr row has 60px item => fraction = max(20/1, 60/2) = 30 => 30 + 10 + 60 = 100
        #expect(try frame("weighted").height == 100)
        // 20px + 10px gap + (1fr + 10px gap + 2fr = 100px => fr = 30 => 30 + 10 + 60) = 130
        #expect(try frame("spanned").height == 130)
    }

    /// Every item needs 20.
    @Test(
        "Limits of the height bound the rows of a grid with an automatic height",
        arguments: [
            ("min-height:80px; grid-template-rows:auto 1fr auto", "", [0, 20, 60]),
            (
                "min-height:100px; box-sizing:border-box; padding:10px 0; grid-template-rows:auto 1fr auto",
                "", [10, 30, 70]
            ),
            ("min-height:90px", "", [0, 30, 60]),
            ("min-height:90px; align-items:center", "", [5, 35, 65]),
            ("min-height:100px; align-content:center", "", [20, 40, 60]),
            ("min-height:80px; align-content:space-between", "", [0, 30, 60]),
            ("max-height:50px; grid-template-rows:20px minmax(0, 1fr) 20px", "", [0, 20, 30]),
            (
                "max-height:50px; grid-template-rows:20px 1fr 20px", "height:40px; overflow:hidden",
                [0, 20, 60]
            ),
            ("max-height:40px; align-content:end", "", [-20, 0, 20]),
            ("max-height:200px; grid-template-rows:20px 1fr 20px", "", [0, 20, 40]),
            // The second row keeps the 60 that its item needs and leaves 20 to the third.
            ("height:100px; grid-template-rows:20px 1fr 1fr", "height:60px", [0, 20, 80]),
        ]
    )
    func heightLimitsBoundRows(style: String, second: String, expected: [Double]) throws {
        let document = HTMLParser.parse(
            "<main style='\(style)'><i></i><b style='\(second)'></b><i></i></main>"
        )
        let result = LayoutEngine.render(
            document,
            css: "body { margin:0 } main { display:grid; width:80px } main * { min-height:20px }",
            viewport: CGSize(width: 200, height: 300)
        )
        let origins = document.descendants.filter { $0.tag == "i" || $0.tag == "b" }.compactMap {
            result.frames[ObjectIdentifier($0)].map { Double($0.minY) }
        }
        #expect(origins == expected)
    }

    /// The grid is 120 wide and the first item has content that is 80 wide.
    @Test(
        "A flexible column is at least as wide as its items need",
        arguments: [
            ("1fr 1fr", "", 80, 40),
            ("1fr 1fr", "width:90px", 90, 30),
            ("1fr 1fr", "margin:0 5px", 90, 30),
            ("1fr 1fr", "max-width:70px", 70, 50),
            // Percentages of the item refer to the column, so they do not take part in its size.
            ("1fr 1fr", "max-width:50%", 80, 40),
            ("1fr 1fr", "padding:0 10%", 80, 40),
            ("1fr 1fr", "margin:0 10%", 80, 40),
            ("1fr 1fr", "min-width:90%", 60, 60),
            ("1fr 1fr", "contain:inline-size", 60, 60),
            ("1fr 1fr", "container-type:inline-size", 60, 60),
            ("1fr 1fr", "contain:size; contain-intrinsic-width:70px", 70, 50),
            ("1fr 1fr", "overflow:hidden", 60, 60),
            ("1fr 1fr", "min-width:0", 60, 60),
            ("minmax(0, 1fr) minmax(0, 1fr)", "", 60, 60),
            // An item across flexible columns needs its own minimum but not its content.
            ("1fr 3fr", "grid-column:1 / 3", 0, 30),
            ("1fr 3fr", "grid-column:1 / 3; min-width:160px", 0, 40),
            (".25fr .25fr", "grid-column:1 / 3; min-width:160px", 0, 80),
        ]
    )
    func flexibleColumnMinimum(columns: String, style: String, x: Double, width: Double) throws {
        let document = HTMLParser.parse("<main><p style='\(style)'><i></i></p><b></b></main>")
        let second = try #require(document.descendants.first { $0.tag == "b" })
        let result = LayoutEngine.render(
            document,
            css: """
                body, p { margin:0 } i { display:inline-block; width:80px }
                main { display:grid; width:120px; grid-template-columns:\(columns) }
                """,
            viewport: CGSize(width: 400, height: 200)
        )
        let frame = try #require(result.frames[ObjectIdentifier(second)])
        #expect([frame.minX, frame.width] == [CGFloat(x), CGFloat(width)])
    }

    /// The grid is 120 wide, so columns that ignore the content are 60 wide.
    @Test(
        "Content that can be compressed does not widen a flexible column",
        arguments: [
            ("<input style='width:100%'>", 60),
            ("<main style='display:flex; width:auto'><input style='width:100%; min-width:0'></main>", 60),
            ("<textarea style='width:100%'></textarea>", 60),
            ("<select style='width:100%'><option>incomprehensibilities</select>", 60),
            ("<u style='min-width:100%'></u>", 60),
            ("<u style='margin:0 40%'></u>", 60),
            ("<u style='contain:strict'><i></i></u>", 60),
            // These have no width that depends on the column.
            ("<input style='width:80px; box-sizing:border-box'>", 80),
            ("<button style='width:100%; padding:0; border:0'><i></i></button>", 80),
            ("<table cellspacing=0 cellpadding=0><td><i></i> <i></i></table>", 80),
        ]
    )
    func compressibleContentInFlexibleColumn(content: String, expected: Double) throws {
        let document = HTMLParser.parse("<main><p></p><b></b></main>")
        let item = try #require(document.descendants.first { $0.tag == "p" })
        for node in HTMLParser.parse("<section>\(content)</section>").descendants where node.tag == "section"
        {
            item.append(node)
        }
        let result = LayoutEngine.render(
            document,
            css: """
                body, p { margin:0 } u { display:block } i { display:inline-block; width:80px }
                main { display:grid; width:120px; grid-template-columns:1fr 1fr }
                """,
            viewport: CGSize(width: 400, height: 200)
        )
        #expect(result.frames[ObjectIdentifier(item)]?.width == CGFloat(expected))
    }

    /// The grid is 100 high, its first row takes 20 and the item in the second one has 300 of content.
    @Test(
        "A flexible row ignores the contents of an item with size containment",
        arguments: [
            ("", 300, 300), ("contain:layout", 300, 300), ("contain:inline-size", 300, 300),
            ("contain:size", 80, 300), ("contain:strict", 80, 300), ("container-type:size", 80, 40),
            ("contain:size; contain-intrinsic-size:auto 5px 90px", 90, 300),
        ]
    )
    func containedItemInFlexibleRow(style: String, item: Double, content: Double) throws {
        let document = HTMLParser.parse("<main><i></i><p style='\(style)'><b></b></p></main>")
        let result = LayoutEngine.render(
            document,
            css: """
                body, p { margin:0 } main { display:grid; height:100px; grid-template-rows:20px 1fr }
                b { display:block; height:300px } [style^=container] b { height:50cqh }
                """,
            viewport: CGSize(width: 200, height: 600)
        )
        func height(_ tag: String) -> CGFloat? {
            document.descendants.first { $0.tag == tag }
                .flatMap { result.frames[ObjectIdentifier($0)]?.height }
        }
        #expect(height("p") == CGFloat(item))
        #expect(height("b") == CGFloat(content))
    }

    @Test(
        "A box with size containment takes its height from the style",
        arguments: [
            ("contain:size", 0), ("contain:size; min-height:12px", 12), ("contain:size; height:14px", 14),
            ("contain:size; contain-intrinsic-height:auto 25px", 25),
            ("contain:size; contain-intrinsic-size:30px", 30),
            ("contain-intrinsic-size:30px", 40),
            ("contain:size; width:40px; aspect-ratio:2", 20),
            ("contain:size; display:grid; grid-template-rows:10px 1fr minmax(5px, 9px); gap:2px", 23),
            ("contain:size; display:grid; grid-auto-rows:30px", 0),
        ]
    )
    func containedHeight(style: String, expected: Double) throws {
        let document = HTMLParser.parse("<main style='\(style)'><i></i></main>")
        let main = try #require(document.descendants.first { $0.tag == "main" })
        let result = LayoutEngine.render(
            document,
            css: "body { margin:0 } i { display:block; height:40px }",
            viewport: CGSize(width: 200, height: 200)
        )
        #expect(result.frames[ObjectIdentifier(main)]?.height == CGFloat(expected))
    }

    /// Five items fill rows of 20, so `rows` tells how many rows the template repeats.
    @Test(
        "Limits of the height count the repeated rows of a grid with an automatic height",
        arguments: [
            ("", 1), ("height:70px", 3), ("max-height:70px", 3), ("min-height:70px", 4),
            ("min-height:60px", 3), ("min-height:90px; max-height:70px", 4), ("max-height:10px", 1),
            ("max-height:70px; box-sizing:border-box; padding:10px 0", 2),
            ("max-height:70px; row-gap:10px", 2), ("min-height:70px; row-gap:10px", 3),
        ]
    )
    func heightLimitsCountRepeatedRows(style: String, rows: Int) {
        let document = HTMLParser.parse("<main style='\(style)'><i></i><i></i><i></i><i></i><i></i></main>")
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:0 }
                main { display:grid; grid-auto-flow:column; grid-template-rows:repeat(auto-fill, 20px) }
                """,
            viewport: CGSize(width: 200, height: 200)
        )
        let origins = document.descendants.filter { $0.tag == "i" }.compactMap {
            result.frames[ObjectIdentifier($0)]?.minY
        }
        #expect(Set(origins).count == rows)
    }

    @Test(
        "Alignment keywords for overflow and legacy keep the position they come with",
        arguments: [
            ("place-items:safe center", 20, 20, 20), ("place-items:unsafe end", 20, 40, 40),
            ("justify-items:legacy center", 20, 20, 0), ("place-content:unsafe center", 20, 20, 20),
            ("place-content:safe end", 20, 40, 40),
            ("place-items:safe center", 100, 0, 0), ("place-items:unsafe center", 100, -20, -20),
            ("place-items:center", 100, -20, -20), ("place-content:safe center", 100, 0, 0),
            ("place-content:unsafe end", 100, -40, -40), ("place-content:space-around", 100, 0, 0),
        ]
    )
    func overflowAlignment(style: String, size: Int, x: Double, y: Double) throws {
        let tracks = style.contains("content") ? "auto" : "60px"
        let document = HTMLParser.parse(
            "<main style='\(style); grid-template:\(tracks) / \(tracks)'><i></i></main>"
        )
        let item = try #require(document.descendants.first { $0.tag == "i" })
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:0 } main { display:grid; width:60px; height:60px }
                i { width:\(size)px; height:\(size)px }
                """,
            viewport: CGSize(width: 200, height: 200)
        )
        #expect(result.frames[ObjectIdentifier(item)]?.origin == CGPoint(x: x, y: y))
    }

    @Test(
        "Shorthands lay out like their longhands",
        arguments: [
            (
                "display:grid; grid:auto-flow 30px / 1fr 2fr",
                "display:grid; grid-auto-rows:30px; grid-template-columns:1fr 2fr", [0, 30, 0]
            ),
            (
                "display:grid; grid:40px 20px / auto-flow 50px",
                "display:grid; grid-template-rows:40px 20px; grid-auto-flow:column; grid-auto-columns:50px",
                [0, 0, 50]
            ),
            (
                "display:grid; grid-template:'. a' 40px 'b b' / 30px 1fr",
                """
                display:grid; grid-template-areas:'. a' 'b b'; grid-template-rows:40px auto;
                grid-template-columns:30px 1fr
                """, [30, 0, 0]
            ),
            (
                "display:grid; grid-template-columns:10px; place-content:center",
                "display:grid; grid-template-columns:10px; align-content:center; justify-content:center",
                [40, 40, 40]
            ),
            (
                "display:flex; flex-wrap:wrap; place-content:center",
                "display:flex; flex-wrap:wrap; justify-content:center; padding:45px 0", [30, 40, 50]
            ),
            (
                "display:flex; place-content:end center; place-items:center",
                "display:flex; align-content:end; justify-content:center; align-items:center", [30, 40, 50]
            ),
        ]
    )
    func shorthandLayout(shorthand: String, longhands: String, x: [Double]) throws {
        func frames(_ style: String) -> [CGRect] {
            let document = HTMLParser.parse(
                "<main style=\"\(style)\"><i class=a></i><i class=b></i><i></i></main>"
            )
            let result = LayoutEngine.render(
                document,
                css: """
                    body { margin:0 } i { width:10px; height:10px }
                    main { width:90px; height:100px; box-sizing:border-box }
                    [style*="'"] .a { grid-area:a } [style*="'"] .b { grid-area:b }
                    """,
                viewport: CGSize(width: 200, height: 200)
            )
            return document.descendants.filter { $0.tag == "i" }.compactMap {
                result.frames[ObjectIdentifier($0)]
            }
        }
        #expect(frames(shorthand) == frames(longhands))
        #expect(frames(shorthand).map { Double($0.minX) } == x)
    }

    @Test("stretched grid and flex items reuse layout without altering constrained or dependent descendants")
    func stretchedLayoutReusePreservesConstrainedAndDependentDescendants() throws {
        let document = HTMLParser.parse(
            """
            <div id="outer">
                <div id="nested-grid">
                    <div id="deep-a"><p>one</p></div>
                    <div id="deep-b"><p>two</p><p>three</p></div>
                </div>
                <div id="stretched-block"><span>short</span></div>
                <div id="capped-block">short</div>
                <div id="pct-host"><div id="pct-child"></div></div>
                <div id="col-flex"><div id="flex-a"></div><div id="flex-b"></div></div>
                <div id="tall-col"></div>
            </div>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                body, p { margin: 0; font: 14px/20px Menlo }
                #outer { display: grid; grid-template-columns: repeat(6, 60px); width: 360px }
                #nested-grid { display: grid; grid-template-columns: 30px 30px }
                #capped-block { max-height: 24px }
                #pct-child { height: 50% }
                #col-flex { display: flex; flex-direction: column }
                #flex-a { flex: 1; min-height: 0; height: 60px }
                #flex-b { flex: 1; min-height: 0; height: 20px }
                #tall-col { height: 80px }
                """,
            viewport: CGSize(width: 400, height: 300)
        )
        func frame(_ id: String) throws -> CGRect {
            let node = try #require(document.descendants.first { $0["id"] == id })
            return try #require(result.frames[ObjectIdentifier(node)])
        }

        // Stretched block grows to row height (80px), while max-height stays capped (24px).
        #expect(try frame("stretched-block").height == 80)
        #expect(try frame("capped-block").height == 24)
        // Percentage-height descendant resolves against stretched parent height (50% of 80 = 40).
        #expect(try frame("pct-child").height == 40)
        // Nested grid stretches to 80px and its stretched auto-row cells stretch to match.
        #expect(try frame("nested-grid").height == 80)
        #expect(try frame("deep-a").height == 80)
        #expect(try frame("deep-b").height == 80)
        // Column flex with `flex: 1` (0% basis) splits definite 80px evenly (40px each).
        #expect(try frame("col-flex").height == 80)
        #expect(try frame("flex-a").height == 40)
        #expect(try frame("flex-b").height == 40)
    }

    @Test(
        "minmax tracks with intrinsic maxima expand to their growth limits and freeze in tight space",
        arguments: [
            (
                width: 180.0, justify: "center", expectedX: [16.0, 40.0, 148.0],
                expectedW: [16.0, 100.0, 16.0]
            ),
            (
                width: 148.0, justify: "center", expectedX: [0.0, 24.0, 132.0],
                expectedW: [16.0, 100.0, 16.0]
            ),
            (width: 100.0, justify: "center", expectedX: [0.0, 24.0, 84.0], expectedW: [16.0, 52.0, 16.0]),
            (
                width: 180.0, justify: "normal", expectedX: [0.0, 24.0, 164.0],
                expectedW: [16.0, 132.0, 16.0]
            ),
        ]
    )
    func minmaxIntrinsicColumnSizing(
        width: Double,
        justify: String,
        expectedX: [Double],
        expectedW: [Double]
    ) {
        let engine = makeEngine()
        let grid = box(
            "div",
            style: [
                "display": "grid",
                "grid-template-columns": "min-content minmax(0, auto) min-content",
                "column-gap": "8px",
                "justify-content": justify,
            ],
            engine: engine
        )
        let lead = box("b", style: ["width": "16px", "height": "16px"], engine: engine, parent: grid)
        let middle = box("span", engine: engine, parent: grid)
        middle.children = [
            box(
                "i",
                style: ["display": "inline-block", "width": "40px", "height": "16px"],
                engine: engine,
                parent: middle
            ),
            box(
                "i",
                style: ["display": "inline-block", "width": "60px", "height": "16px"],
                engine: engine,
                parent: middle
            ),
        ]
        let trail = box("b", style: ["width": "16px", "height": "16px"], engine: engine, parent: grid)
        grid.children = [lead, middle, trail]

        _ = engine.grid(grid, width: width, height: nil)

        #expect(grid.children.map { Double($0.frame.minX) } == expectedX)
        #expect(grid.children.map { Double($0.frame.width) } == expectedW)
    }

    @Test(
        "minmax intrinsic maxima distinguish auto, max-content, min-content, flex precedence, and inline-flex hosts"
    )
    func minmaxIntrinsicMaximumVariants() throws {
        let document = HTMLParser.parse(
            """
            <div id="host">
                <div id="button">
                    <b id="lead"></b>
                    <span id="label"><i></i><i></i></span>
                    <b id="trail"></b>
                </div>
            </div>
            <div id="max-only"><b id="m1"></b><span id="m2"><i></i><i></i></span></div>
            <div id="min-only"><span id="n1"><u>alpha</u> <u>beta</u></span><b id="n2"></b></div>
            <div id="before-fr"><span id="f1"><i></i><i></i></span><b id="f2"></b></div>
            <div id="shared"><span id="s1"></span><span id="s2"></span></div>
            <div id="spanned"><b id="sp"></b><b id="sp-col2"></b></div>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin: 0; font: 10px/12px Menlo }
                #host { display: inline-flex }
                #button {
                    display: grid;
                    grid-template-columns: min-content minmax(0, auto) min-content;
                    column-gap: 6px;
                    justify-content: center;
                }
                #lead, #trail { width: 14px; height: 14px }
                #label i, #m2 i, #f1 i { display: inline-block; width: 30px; height: 14px }
                #max-only { display: grid; grid-template-columns: minmax(10px, max-content) minmax(0, max-content); width: 200px }
                #m1 { width: 4px; height: 10px }
                #min-only { display: grid; grid-template-columns: minmax(0, min-content) 20px; width: 200px }
                #min-only u { display: inline-block; width: 32px; height: 10px }
                #n2 { width: 20px; height: 10px }
                #before-fr { display: grid; grid-template-columns: minmax(0, auto) 1fr; width: 200px }
                #f2 { height: 10px }
                #shared { display: grid; grid-template-columns: minmax(0, auto) minmax(10px, 30px); width: 60px }
                #s1 { width: 80px; height: 10px }
                #s2 { height: 10px }
                #spanned { display: grid; grid-template-columns: 20px minmax(0, auto); justify-content: start; width: 160px }
                #sp { grid-column: 1 / 3; width: 96px; height: 10px }
                #sp-col2 { grid-column: 2; grid-row: 2; height: 10px }
                """,
            viewport: CGSize(width: 400, height: 300)
        )
        func frame(_ id: String) throws -> CGRect {
            let node = try #require(document.descendants.first { $0["id"] == id })
            return try #require(result.frames[ObjectIdentifier(node)])
        }

        // Inline-flex host sizes to max-content (14 + 6 + 60 + 6 + 14 = 100) and middle track fills 60px.
        #expect(try frame("button").width == 100)
        #expect(try frame("lead").minX == 0)
        #expect(try frame("label").minX == 20 && frame("label").width == 60)
        #expect(try frame("trail").minX == 86)

        // minmax(10px, max-content) floors at 10px; minmax(0, max-content) stops at 60px without stretching.
        #expect(try frame("m1").width == 4)
        #expect(try frame("m2").minX == 10 && frame("m2").width == 60)

        // minmax(0, min-content) grows only to min-content (32px), not max-content, and does not stretch.
        #expect(try frame("n1").width == 32)
        #expect(try frame("n2").minX == 32 && frame("n2").width == 20)

        // Maximize Tracks grows minmax(0, auto) to 60px before 1fr receives the remaining 140px.
        #expect(try frame("f1").width == 60)
        #expect(try frame("f2").minX == 60 && frame("f2").width == 140)

        // Free space (50px) splits equally across minmax(0, auto) and minmax(10px, 30px); second freezes at 30px.
        #expect(try frame("s1").width == 80)
        #expect(try frame("s2").minX == 30 && frame("s2").width == 30)

        // Spanning item raises minmax(0, auto) growth limit from 0 to 76px (96 - 20).
        #expect(try frame("sp").width == 96)
        #expect(try frame("sp-col2").minX == 20 && frame("sp-col2").width == 76)
    }

    @Test("minmax intrinsic row tracks size under indefinite, tight, flexible, and stretched heights")
    func minmaxIntrinsicRowSizing() {
        let engine = makeEngine()

        // Indefinite height: minmax(0, auto), minmax(20px, auto), and minmax(0, max-content) expand to content.
        let indefinite = box(
            "div",
            style: [
                "display": "grid",
                "grid-template-columns": "80px",
                "grid-template-rows": "minmax(0, auto) minmax(20px, auto) minmax(0, max-content)",
            ],
            engine: engine
        )
        let r0 = box("b", style: ["height": "34px"], engine: engine, parent: indefinite)
        let r1 = box("b", style: ["height": "10px"], engine: engine, parent: indefinite)
        let r2 = box("b", style: ["height": "26px"], engine: engine, parent: indefinite)
        indefinite.children = [r0, r1, r2]
        let totalHeight = engine.grid(indefinite, width: 80, height: nil)
        #expect(totalHeight == 80)
        #expect(r0.frame.minY == 0 && r0.frame.height == 34)
        #expect(r1.frame.minY == 34)
        #expect(r2.frame.minY == 54 && r2.frame.height == 26)

        // Definite tight height: freeze the smaller row at its growth limit and give the rest to the taller row.
        let tight = box(
            "div",
            style: [
                "display": "grid",
                "grid-template-columns": "80px",
                "grid-template-rows": "minmax(0, auto) minmax(0, auto)",
            ],
            engine: engine
        )
        let t0 = box("b", style: ["height": "60px"], engine: engine, parent: tight)
        let t1 = box("b", style: ["height": "20px"], engine: engine, parent: tight)
        tight.children = [t0, t1]
        _ = engine.grid(tight, width: 80, height: 50)
        #expect(t0.frame.minY == 0)
        #expect(t1.frame.minY == 30)

        // Definite height with align-content: normal stretches minmax(0, auto) but not minmax(0, max-content).
        let stretched = box(
            "div",
            style: [
                "display": "grid",
                "grid-template-columns": "80px",
                "grid-template-rows": "minmax(0, auto) minmax(0, max-content)",
            ],
            engine: engine
        )
        let a0 = box("b", engine: engine, parent: stretched)
        a0.children = [box("i", style: ["display": "block", "height": "20px"], engine: engine, parent: a0)]
        let a1 = box("b", engine: engine, parent: stretched)
        a1.children = [box("i", style: ["display": "block", "height": "20px"], engine: engine, parent: a1)]
        stretched.children = [a0, a1]
        _ = engine.grid(stretched, width: 80, height: 100)
        #expect(a0.frame.height == 80)
        #expect(a1.frame.minY == 80 && a1.frame.height == 20)

        // Definite height with flexible row: minmax(0, auto) takes its growth limit before 1fr gets the remainder.
        let mixed = box(
            "div",
            style: [
                "display": "grid",
                "grid-template-columns": "80px",
                "grid-template-rows": "minmax(0, auto) 1fr",
            ],
            engine: engine
        )
        let x0 = box("b", style: ["height": "25px"], engine: engine, parent: mixed)
        let x1 = box("b", engine: engine, parent: mixed)
        mixed.children = [x0, x1]
        _ = engine.grid(mixed, width: 80, height: 100)
        #expect(x0.frame.minY == 0 && x0.frame.height == 25)
        #expect(x1.frame.minY == 25 && x1.frame.height == 75)
    }

    @Test("preferredGridWidth resolves minmax intrinsic maxima under min-content and max-content constraints")
    func preferredGridWidthForMinmaxIntrinsicTracks() {
        let engine = makeEngine()
        func measure(_ template: String, constraint: Engine.WidthConstraint) -> Double {
            let grid = box(
                "div",
                style: ["display": "grid", "grid-template-columns": template],
                engine: engine
            )
            let item = box("div", engine: engine, parent: grid)
            item.children = [
                box(
                    "i",
                    style: ["display": "inline-block", "width": "30px", "height": "10px"],
                    engine: engine,
                    parent: item
                ),
                box(
                    "i",
                    style: ["display": "inline-block", "width": "50px", "height": "10px"],
                    engine: engine,
                    parent: item
                ),
            ]
            grid.children = [item]
            return engine.preferredGridWidth(of: grid, width: 200, height: nil, constraint: constraint)
        }

        #expect(measure("minmax(0, auto)", constraint: .minContent) == 0)
        #expect(measure("minmax(0, auto)", constraint: .maxContent) == 80)
        #expect(measure("minmax(12px, auto)", constraint: .minContent) == 12)
        #expect(measure("minmax(12px, auto)", constraint: .maxContent) == 80)
        #expect(measure("minmax(0, min-content)", constraint: .minContent) == 0)
        #expect(measure("minmax(0, min-content)", constraint: .maxContent) == 50)
        #expect(measure("minmax(0, max-content)", constraint: .minContent) == 0)
        #expect(measure("minmax(0, max-content)", constraint: .maxContent) == 80)
        #expect(measure("minmax(max-content, min-content)", constraint: .minContent) == 80)
        #expect(measure("minmax(max-content, min-content)", constraint: .maxContent) == 80)
    }

    @Test(
        "Named grid lines handle multi-name brackets, repeat(), occurrences, spans, and implicit area edges"
    )
    func namedGridLinesAndSpans() {
        let engine = makeEngine()
        let grid = box(
            "div",
            style: [
                "display": "grid",
                "grid-template-columns": "[outer main-start] 20px repeat(2, [mid nav] 30px [end]) [main-end]",
                "grid-template-rows": "[top] 15px [bottom]",
            ],
            engine: engine
        )
        let a = box(
            "div",
            style: ["grid-column": "main-start / main-end", "grid-row": "top / bottom"],
            engine: engine,
            parent: grid
        )
        let b = box(
            "div",
            style: ["grid-column": "nav 2 / end 2", "grid-row": "1"],
            engine: engine,
            parent: grid
        )
        let c = box(
            "div",
            style: ["grid-column": "1 / span 2 nav", "grid-row": "1"],
            engine: engine,
            parent: grid
        )
        let d = box("div", style: ["grid-column": "main", "grid-row": "1"], engine: engine, parent: grid)
        let e = box(
            "div",
            style: ["grid-column": "-1 mid / main-end", "grid-row": "1"],
            engine: engine,
            parent: grid
        )
        let f = box(
            "div",
            style: ["grid-column": "span nav / -1", "grid-row": "1"],
            engine: engine,
            parent: grid
        )
        grid.children = [a, b, c, d, e, f]
        _ = engine.grid(grid, width: 200, height: nil)

        // Tracks: col 0 = 20px [outer main-start], col 1 = 30px [mid nav], col 2 = 30px [end mid nav], end line = [end main-end]
        #expect(a.frame.minX == 0 && a.frame.width == 80 && a.frame.height == 15)
        #expect(b.frame.minX == 50 && b.frame.width == 30)
        #expect(c.frame.minX == 0 && c.frame.width == 50)
        #expect(d.frame.minX == 0 && d.frame.width == 80)
        #expect(e.frame.minX == 50 && e.frame.width == 30)
        #expect(f.frame.minX == 50 && f.frame.width == 30)
    }

    @Test("Multi-track grid-auto-columns and grid-auto-rows cycle in both positive and negative indices")
    func multiTrackImplicitGrids() {
        let engine = makeEngine()
        let grid = box(
            "div",
            style: [
                "display": "grid",
                "grid-template-columns": "50px",
                "grid-auto-columns": "10px 20px 30px",
                "grid-auto-rows": "12px 24px",
            ],
            engine: engine
        )
        // Explicit col 0 (line 1..2) = 50px; negative implicit cols cycle backward from 30px:
        // line -1 = 1, -2 = 0 (50px), -3 = -1 (30px), -4 = -2 (20px), -5 = -3 (10px).
        let neg1 = box(
            "div",
            style: ["grid-column": "-2 / -1", "grid-row": "1"],
            engine: engine,
            parent: grid
        )
        let neg2 = box(
            "div",
            style: ["grid-column": "-3 / -2", "grid-row": "1"],
            engine: engine,
            parent: grid
        )
        let neg3 = box(
            "div",
            style: ["grid-column": "-4 / -3", "grid-row": "1"],
            engine: engine,
            parent: grid
        )
        let neg4 = box(
            "div",
            style: ["grid-column": "-5 / -4", "grid-row": "1"],
            engine: engine,
            parent: grid
        )
        let exp = box("div", style: ["grid-column": "1 / 2", "grid-row": "1"], engine: engine, parent: grid)
        let pos1 = box("div", style: ["grid-column": "2 / 3", "grid-row": "2"], engine: engine, parent: grid)
        let pos2 = box("div", style: ["grid-column": "3 / 4", "grid-row": "3"], engine: engine, parent: grid)
        let pos3 = box("div", style: ["grid-column": "4 / 5", "grid-row": "4"], engine: engine, parent: grid)
        grid.children = [neg1, neg2, neg3, neg4, exp, pos1, pos2, pos3]
        _ = engine.grid(grid, width: 400, height: nil)

        #expect(neg1.frame.width == 50)
        #expect(neg2.frame.width == 30)
        #expect(neg3.frame.width == 20)
        #expect(neg4.frame.width == 10)
        #expect(exp.frame.width == 50)
        #expect(pos1.frame.width == 10 && pos1.frame.height == 24)
        #expect(pos2.frame.width == 20 && pos2.frame.height == 12)
        #expect(pos3.frame.width == 30 && pos3.frame.height == 24)
    }

    @Test func gridAutoMarginsAbsorbFreeSpaceAndSuppressStretch() throws {
        let document = HTMLParser.parse(
            """
            <!DOCTYPE html>
            <html><body>
              <div id="grid">
                <div id="center"></div>
                <div id="end-x"></div>
                <div id="end-y"></div>
                <div id="auto-size">hi</div>
                <div id="overflow"></div>
              </div>
            </body></html>
            """
        )
        let css = """
            body { margin: 0; }
            #grid { display: grid; grid-template-columns: repeat(5, 100px); grid-auto-rows: 80px; }
            #center { width: 40px; height: 20px; margin: auto; justify-self: start; align-self: start; }
            #end-x { width: 40px; height: 20px; margin-left: auto; margin-right: 10px; justify-self: start; }
            #end-y { width: 40px; height: 20px; margin-top: auto; margin-bottom: 5px; align-self: start; }
            #auto-size { margin: auto; }
            #overflow { width: 130px; height: 90px; margin: auto; }
            """
        let result = LayoutEngine.render(document, css: css, viewport: CGSize(width: 600, height: 200))
        func frame(_ id: String) throws -> CGRect {
            let node = try #require(document.descendants.first { $0["id"] == id })
            return try #require(result.frames[ObjectIdentifier(node)])
        }

        // Dual-axis auto margins center inside (0, 0, 100, 80), beating justify-self/align-self: start.
        #expect(try frame("center") == CGRect(x: 30, y: 30, width: 40, height: 20))
        // Single-side margin-left: auto pushes against margin-right: 10px in cell (100, 0, 100, 80).
        #expect(try frame("end-x") == CGRect(x: 150, y: 0, width: 40, height: 20))
        // Single-side margin-top: auto pushes against margin-bottom: 5px in cell (200, 0, 100, 80).
        #expect(try frame("end-y") == CGRect(x: 200, y: 55, width: 40, height: 20))
        // Auto margins suppress stretch on both axes when width/height are auto.
        let autoSized = try frame("auto-size")
        #expect(autoSized.width < 100 && autoSized.height < 80)
        #expect(abs((autoSized.minX - 300) - (400 - autoSized.maxX)) <= 1)
        #expect(abs(autoSized.minY - (80 - autoSized.maxY)) <= 1)
        // Negative free space collapses auto margins to 0 without shifting negative.
        #expect(try frame("overflow") == CGRect(x: 400, y: 0, width: 130, height: 90))
    }

    @Test("baseline and last baseline align grid items, grow auto rows, and fall back on inline axis")
    func gridBaselineAndLastBaselineAlignment() throws {
        func textY(_ text: String, in commands: [DrawCommand]) -> Double? {
            for command in commands {
                if case .text(let value, _, _, let origin, _) = command, value == text {
                    return Double(origin.y)
                }
            }
            return nil
        }

        let document = HTMLParser.parse(
            """
            <!DOCTYPE html><body>
              <div id="first">
                <div id="a">Small</div>
                <div id="b">Tall</div>
              </div>
              <div id="last">
                <div id="c">One<br>Two</div>
                <div id="d">End</div>
              </div>
              <div id="inline"><div id="e">Right</div></div>
            </body>
            """
        )
        let css = """
            body { margin: 0; font: 16px/20px Times; }
            #first { display: grid; grid-template-columns: 100px 100px; align-items: first baseline; }
            #a { font-size: 14px; padding-top: 24px; }
            #b { font-size: 30px; line-height: 40px; }
            #last { display: grid; grid-template-columns: 100px 100px; grid-template-rows: 90px; align-items: last baseline; }
            #c { line-height: 20px; }
            #d { line-height: 20px; padding-bottom: 16px; }
            #inline { display: grid; grid-template-columns: 200px; justify-items: last baseline; }
            #e { width: 50px; height: 20px; }
            """
        let result = LayoutEngine.render(document, css: css, viewport: CGSize(width: 400, height: 300))
        func frame(_ id: String) throws -> CGRect {
            let node = try #require(document.descendants.first { $0["id"] == id })
            return try #require(result.frames[ObjectIdentifier(node)])
        }

        // First-baseline items share one text baseline, and the auto row grows to contain both boxes.
        let smallY = try #require(textY("Small", in: result.displayList.commands))
        let tallY = try #require(textY("Tall", in: result.displayList.commands))
        #expect(abs(smallY - tallY) < 0.5)
        let firstFrame = try frame("first")
        let bFrame = try frame("b")
        #expect(firstFrame.height >= bFrame.maxY - firstFrame.minY - 0.5)

        // Last-baseline items align the bottom text baseline ("Two") with "End" inside the 90px row.
        let twoY = try #require(textY("Two", in: result.displayList.commands))
        let endY = try #require(textY("End", in: result.displayList.commands))
        #expect(abs(twoY - endY) < 0.5)
        let dFrame = try frame("d")
        let lastFrame = try frame("last")
        #expect(abs(dFrame.maxY - lastFrame.maxY) < 0.5)

        // In horizontal-tb, inline-axis `justify-items: last baseline` falls back to `end`.
        #expect(try frame("e").maxX == 200)
    }

    @Test("Absolutely positioned grid children use their grid area as containing block")
    func gridAbsoluteContainingBlock() throws {
        let document = HTMLParser.parse(
            """
            <!DOCTYPE html><body>
              <div id="grid">
                <div id="col2"></div>
                <div id="pct"></div>
                <div id="span"></div>
                <div id="named"></div>
                <div id="auto-start"></div>
                <div id="auto-end"></div>
                <div id="auto-both"></div>
                <div id="missing-line"></div>
                <div id="oob-line"></div>
                <div id="unanchored-span"></div>
                <div id="reversed"></div>
                <div id="equal"></div>
                <div id="static-align"></div>
                <div id="auto-margin"></div>
                <div id="fixed"></div>
              </div>
              <div id="transformed">
                <div id="fixed-in-cb"></div>
              </div>
              <div id="rtl">
                <div id="rtl-static"></div>
              </div>
            </body>
            """
        )
        let css = """
            body { margin: 0; }
            #grid {
              position: relative;
              display: grid;
              grid-template-columns: [a] 50px [b] 100px [c] 80px [d];
              grid-template-rows: 40px 60px;
              column-gap: 10px;
              row-gap: 20px;
              padding: 15px 25px;
              width: 250px;
              height: 120px;
            }
            #grid > div { position: absolute; }
            #col2 { grid-column: 2 / 3; grid-row: 1 / 2; inset: 0; }
            #pct { grid-column: 2 / 3; grid-row: 2 / 3; left: 10px; top: 5px; width: 50%; height: 50%; }
            #span { grid-column: 1 / span 2; grid-row: 1 / 3; inset: 0; }
            #named { grid-column: b / d; grid-row: 2 / 3; inset: 0; }
            #auto-start { grid-column: auto / 2; grid-row: 1 / 2; inset: 0; }
            #auto-end { grid-column: 3 / auto; grid-row: 2 / auto; inset: 0; }
            #auto-both { grid-column: auto / auto; grid-row: auto / auto; inset: 0; }
            #missing-line { grid-column: nope / 3; grid-row: 1 / 2; inset: 0; }
            #oob-line { grid-column: 2 / 9; grid-row: 1 / 2; inset: 0; }
            #unanchored-span { grid-column: span 2 / auto; grid-row: 1 / 2; inset: 0; }
            #reversed { grid-column: 3 / 1; grid-row: 1 / 2; inset: 0; }
            #equal { grid-column: 2 / 2; grid-row: 1 / 2; inset: 0; }
            #static-align {
              grid-column: 2 / 3;
              grid-row: 2 / 3;
              width: 30px;
              height: 20px;
              justify-self: end;
              align-self: center;
            }
            #auto-margin {
              grid-column: 2 / 3;
              grid-row: 1 / 2;
              inset: 0;
              width: 40px;
              height: 20px;
              margin: auto;
            }
            #grid > #fixed { position: fixed; grid-column: 2 / 3; grid-row: 2 / 3; left: 4px; top: 6px; width: 10px; height: 10px; }
            #transformed {
              display: grid;
              transform: translate(0);
              grid-template-columns: 100px 100px;
              grid-template-rows: 50px 50px;
              width: 200px;
              height: 100px;
            }
            #fixed-in-cb {
              position: fixed;
              grid-column: 2 / 3;
              grid-row: 2 / 3;
              left: 5px;
              top: 7px;
              width: 10px;
              height: 10px;
            }
            #rtl {
              position: relative;
              direction: rtl;
              display: grid;
              grid-template-columns: 100px 120px;
              grid-template-rows: 40px;
              width: 220px;
              height: 40px;
            }
            #rtl-static {
              position: absolute;
              grid-column: 2 / 3;
              grid-row: 1 / 2;
              width: 20px;
              height: 10px;
              justify-self: end;
            }
            """
        let result = LayoutEngine.render(document, css: css, viewport: CGSize(width: 400, height: 300))
        func frame(_ id: String) throws -> CGRect {
            let node = try #require(document.descendants.first { $0["id"] == id })
            return try #require(result.frames[ObjectIdentifier(node)])
        }

        // Content origin is (25, 15). Columns: [25..75], [85..185], [195..275]. Rows: [15..55], [75..135].
        // Padding box is (0, 0, 300, 150).
        #expect(try frame("col2") == CGRect(x: 85, y: 15, width: 100, height: 40))
        #expect(try frame("pct") == CGRect(x: 95, y: 80, width: 50, height: 30))
        #expect(try frame("span") == CGRect(x: 25, y: 15, width: 160, height: 120))
        #expect(try frame("named") == CGRect(x: 85, y: 75, width: 190, height: 60))
        #expect(try frame("auto-start") == CGRect(x: 0, y: 15, width: 75, height: 40))
        #expect(try frame("auto-end") == CGRect(x: 195, y: 75, width: 105, height: 75))
        #expect(try frame("auto-both") == CGRect(x: 0, y: 0, width: 300, height: 150))
        #expect(try frame("missing-line") == CGRect(x: 0, y: 15, width: 185, height: 40))
        #expect(try frame("oob-line") == CGRect(x: 85, y: 15, width: 215, height: 40))
        #expect(try frame("unanchored-span") == CGRect(x: 0, y: 15, width: 300, height: 40))
        #expect(try frame("reversed") == CGRect(x: 25, y: 15, width: 160, height: 40))
        #expect(try frame("equal") == CGRect(x: 85, y: 15, width: 215, height: 40))
        #expect(try frame("static-align") == CGRect(x: 155, y: 95, width: 30, height: 20))
        #expect(try frame("auto-margin") == CGRect(x: 115, y: 25, width: 40, height: 20))
        #expect(try frame("fixed") == CGRect(x: 4, y: 6, width: 10, height: 10))
        let transformed = try frame("transformed")
        #expect(
            try frame("fixed-in-cb")
                == CGRect(x: transformed.minX + 5, y: transformed.minY + 7, width: 10, height: 10)
        )
        let rtl = try frame("rtl")
        // In RTL, column 2 occupies [0..120] and justify-self: end aligns to its left edge.
        #expect(try frame("rtl-static") == CGRect(x: rtl.minX, y: rtl.minY, width: 20, height: 10))
    }

    @Test("column and row subgrids inherit parent track sizes and gaps")
    func subgridColumnsRowsAndBothAxes() throws {
        let document = HTMLParser.parse(
            """
            <main id="parent">
              <section id="col-sub">
                <div id="c1"></div><div id="c2"></div><div id="c3"></div>
              </section>
              <section id="row-sub">
                <div id="r1"></div><div id="r2"></div>
              </section>
              <section id="both-sub">
                <div id="b1"></div><div id="b2"></div><div id="b3"></div><div id="b4"></div><div id="b5"></div>
              </section>
            </main>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin: 0 }
                #parent {
                  display: grid;
                  grid-template-columns: 60px 100px 80px;
                  grid-template-rows: 30px 50px 40px;
                  column-gap: 10px;
                  row-gap: 8px;
                }
                #col-sub {
                  display: grid;
                  grid-column: 1 / 4;
                  grid-row: 1;
                  grid-template-columns: subgrid;
                }
                #row-sub {
                  display: grid;
                  grid-column: 2;
                  grid-row: 2 / 4;
                  grid-template-rows: subgrid;
                  grid-template-columns: 100px;
                }
                #both-sub {
                  display: grid;
                  grid-column: 1 / 3;
                  grid-row: 2 / 4;
                  grid-template-columns: subgrid;
                  grid-template-rows: subgrid;
                }
                #b5 { grid-column: 5; grid-row: 5 }
                """,
            viewport: CGSize(width: 400, height: 300)
        )
        func frame(_ id: String) throws -> CGRect {
            let node = try #require(document.descendants.first { $0["id"] == id })
            return try #require(result.frames[ObjectIdentifier(node)])
        }

        // Column subgrid inherits [60, 100, 80] and column-gap 10.
        #expect(try frame("c1") == CGRect(x: 0, y: 0, width: 60, height: 30))
        #expect(try frame("c2") == CGRect(x: 70, y: 0, width: 100, height: 30))
        #expect(try frame("c3") == CGRect(x: 180, y: 0, width: 80, height: 30))

        // Row subgrid inherits [50, 40] and row-gap 8 (starting at y = 30 + 8 = 38).
        #expect(try frame("r1") == CGRect(x: 70, y: 38, width: 100, height: 50))
        #expect(try frame("r2") == CGRect(x: 70, y: 96, width: 100, height: 40))

        // Both-axis subgrid inherits [60, 100] x [50, 40]. Explicit b5 clamps to the last track
        // (1, 1) during definite placement before auto-placed b4 clamps into the last row (0, 1).
        #expect(try frame("b1") == CGRect(x: 0, y: 38, width: 60, height: 50))
        #expect(try frame("b2") == CGRect(x: 70, y: 38, width: 100, height: 50))
        #expect(try frame("b3") == CGRect(x: 0, y: 96, width: 60, height: 40))
        #expect(try frame("b4") == CGRect(x: 0, y: 96, width: 60, height: 40))
        #expect(try frame("b5") == CGRect(x: 70, y: 96, width: 100, height: 40))
    }

    @Test("subgrid children contribute intrinsic sizes to parent auto tracks")
    func subgridIntrinsicParentTrackSizing() throws {
        let document = HTMLParser.parse(
            """
            <main id="parent">
              <div id="direct-a"></div>
              <div id="direct-b"></div>
              <section id="sub">
                <div id="s1"></div>
                <div id="s2"></div>
              </section>
            </main>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin: 0 }
                #parent {
                  display: grid;
                  grid-template-columns: auto auto;
                  grid-template-rows: auto auto;
                  column-gap: 10px;
                  row-gap: 6px;
                  justify-content: start;
                }
                #direct-a { width: 40px; height: 20px }
                #direct-b { width: 30px; height: 20px }
                #sub {
                  display: grid;
                  grid-column: 1 / 3;
                  grid-row: 1 / 3;
                  grid-template-columns: subgrid;
                  grid-template-rows: subgrid;
                  padding-left: 12px;
                  padding-top: 8px;
                }
                #s1 { width: 80px; height: 25px }
                #s2 { width: 110px; height: 45px; grid-column: 2; grid-row: 2 }
                """,
            viewport: CGSize(width: 400, height: 300)
        )
        func frame(_ id: String) throws -> CGRect {
            let node = try #require(document.descendants.first { $0["id"] == id })
            return try #require(result.frames[ObjectIdentifier(node)])
        }

        // Column 1 = max(40, 80 + 12) = 92; column 2 = max(30, 110) = 110.
        // Row 1 = max(20, 25 + 8) = 33; row 2 = max(0, 45) = 45.
        #expect(try frame("direct-a").width == 40)
        #expect(try frame("direct-b").minX == 102)
        #expect(try frame("s1") == CGRect(x: 12, y: 8, width: 80, height: 25))
        #expect(try frame("s2") == CGRect(x: 102, y: 39, width: 110, height: 45))
    }

    @Test("subgrid gap overrides and outer border/padding align inner tracks with parent")
    func subgridGapOverrideAndOuterEdges() throws {
        let document = HTMLParser.parse(
            """
            <main id="parent">
              <section id="wider-gap">
                <div id="w1"></div><div id="w2"></div><div id="w3"></div>
              </section>
              <section id="zero-gap">
                <div id="z1"></div><div id="z2"></div>
              </section>
              <section id="padded">
                <div id="p1"></div><div id="p2"></div>
              </section>
            </main>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin: 0 }
                #parent {
                  display: grid;
                  grid-template-columns: 100px 100px 100px;
                  grid-template-rows: 20px 20px 20px;
                  column-gap: 10px;
                }
                #wider-gap {
                  display: grid;
                  grid-column: 1 / 4;
                  grid-row: 1;
                  grid-template-columns: subgrid;
                  column-gap: 20px;
                }
                #zero-gap {
                  display: grid;
                  grid-column: 1 / 3;
                  grid-row: 2;
                  grid-template-columns: subgrid;
                  column-gap: 0px;
                }
                #padded {
                  display: grid;
                  grid-column: 1 / 3;
                  grid-row: 3;
                  grid-template-columns: subgrid;
                  margin-left: 5px;
                  border-left: 3px solid black;
                  padding-left: 12px;
                  padding-right: 15px;
                  border-right: 5px solid black;
                }
                """,
            viewport: CGSize(width: 400, height: 200)
        )
        func frame(_ id: String) throws -> CGRect {
            let node = try #require(document.descendants.first { $0["id"] == id })
            return try #require(result.frames[ObjectIdentifier(node)])
        }

        // deltaGap = +10 -> half = 5 -> tracks [95, 90, 95] with gap 20 (centers at 105 and 215).
        #expect(try frame("w1") == CGRect(x: 0, y: 0, width: 95, height: 20))
        #expect(try frame("w2") == CGRect(x: 115, y: 0, width: 90, height: 20))
        #expect(try frame("w3") == CGRect(x: 225, y: 0, width: 95, height: 20))

        // deltaGap = -10 -> half = -5 -> tracks [105, 105] with gap 0.
        #expect(try frame("z1") == CGRect(x: 0, y: 20, width: 105, height: 20))
        #expect(try frame("z2") == CGRect(x: 105, y: 20, width: 105, height: 20))

        // startMBP = 5 + 3 + 12 = 20, endMBP = 15 + 5 = 20 -> tracks [80, 80] with inherited gap 10.
        #expect(try frame("p1") == CGRect(x: 20, y: 40, width: 80, height: 20))
        #expect(try frame("p2") == CGRect(x: 110, y: 40, width: 80, height: 20))
    }

    @Test("subgrid merges parent line names, local line names, fixed repeat, and serializes resolved tracks")
    func subgridMergedLineNamesAndSerialization() {
        let engine = makeEngine()
        let parent = box(
            "div",
            style: [
                "display": "grid",
                "grid-template-columns": "[outer-start] 80px [mid] 100px [col-end] 60px [outer-end]",
                "grid-template-rows": "[r-top] 30px [r-mid] 50px [r-end]",
                "column-gap": "10px",
                "row-gap": "4px",
            ],
            engine: engine
        )
        let sub = box(
            "div",
            style: [
                "display": "grid",
                "grid-column": "1 / 4",
                "grid-row": "1 / 3",
                "grid-template-columns": "subgrid [sub-a] repeat(2, [rep]) [sub-end]",
                "grid-template-rows": "subgrid [sr-start] [] [sr-end]",
                "padding-left": "10px",
            ],
            engine: engine,
            parent: parent
        )
        let byParentName = box(
            "div",
            style: ["grid-column": "mid / col-end", "grid-row": "sr-start / r-mid"],
            engine: engine,
            parent: sub
        )
        let byRepeatedName = box(
            "div",
            style: ["grid-column": "rep 2 / sub-end", "grid-row": "r-mid / sr-end"],
            engine: engine,
            parent: sub
        )
        sub.children = [byParentName, byRepeatedName]
        parent.children = [sub]

        _ = engine.grid(parent, width: 260, height: nil)

        #expect(byParentName.frame.minX == 80)
        #expect(byParentName.frame.width == 100)
        #expect(byParentName.frame.minY == 0)
        #expect(byParentName.frame.height == 30)

        #expect(byRepeatedName.frame.minX == 190)
        #expect(byRepeatedName.frame.width == 60)
        #expect(byRepeatedName.frame.minY == 34)
        #expect(byRepeatedName.frame.height == 50)

        #expect(
            sub.resolvedGridColumns
                == "[outer-start sub-a] 70px [mid rep] 100px [col-end rep] 60px [outer-end sub-end]"
        )
        #expect(sub.resolvedGridRows == "[r-top sr-start] 30px [r-mid] 50px [r-end sr-end]")
    }

    @Test("nested subgrids inherit and adjust tracks across multiple levels")
    func nestedSubgrids() throws {
        let document = HTMLParser.parse(
            """
            <main id="parent">
              <section id="child">
                <div id="grand">
                  <b id="leaf1"></b>
                  <b id="leaf2"></b>
                </div>
              </section>
            </main>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin: 0 }
                #parent {
                  display: grid;
                  grid-template-columns: 100px 120px;
                  column-gap: 10px;
                }
                #child {
                  display: grid;
                  grid-column: 1 / 3;
                  grid-template-columns: subgrid;
                  padding-left: 15px;
                }
                #grand {
                  display: grid;
                  grid-column: 1 / 3;
                  grid-template-columns: subgrid;
                  padding-left: 5px;
                  column-gap: 20px;
                }
                #leaf1, #leaf2 { height: 12px }
                """,
            viewport: CGSize(width: 300, height: 100)
        )
        func frame(_ id: String) throws -> CGRect {
            let node = try #require(document.descendants.first { $0["id"] == id })
            return try #require(result.frames[ObjectIdentifier(node)])
        }

        // child tracks: [85, 120], gap 10.
        // grand adds padding-left 5 and overrides gap 20 (halfDelta = +5):
        // tracks: [85 - 5 - 5 = 75, 120 - 5 = 115], gap 20.
        // Parent coordinates: leaf1 starts at 15 + 5 = 20, width 75 (ends at 95).
        // leaf2 starts at 95 + 20 = 115, width 115 (ends at 230).
        #expect(try frame("leaf1") == CGRect(x: 20, y: 0, width: 75, height: 12))
        #expect(try frame("leaf2") == CGRect(x: 115, y: 0, width: 115, height: 12))
    }

    @Test("nested subgrid intrinsic sizing accounts for gap overrides and padding at every level")
    func nestedSubgridIntrinsicSizingWithGapOverride() throws {
        let document = HTMLParser.parse(
            """
            <main id="parent">
              <section id="child">
                <div id="grand">
                  <b id="g1"></b>
                  <b id="g2"></b>
                </div>
              </section>
            </main>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin: 0 }
                #parent {
                  display: grid;
                  grid-template-columns: auto auto auto;
                  column-gap: 10px;
                  justify-content: start;
                }
                #child {
                  display: grid;
                  grid-column: 1 / 4;
                  grid-template-columns: subgrid;
                  column-gap: 20px;
                  padding-left: 10px;
                }
                #grand {
                  display: grid;
                  grid-column: 2 / 4;
                  grid-template-columns: subgrid;
                  padding-left: 4px;
                }
                #g1 { width: 50px; height: 12px }
                #g2 { width: 60px; height: 12px }
                """,
            viewport: CGSize(width: 400, height: 100)
        )
        func frame(_ id: String) throws -> CGRect {
            let node = try #require(document.descendants.first { $0["id"] == id })
            return try #require(result.frames[ObjectIdentifier(node)])
        }

        // child halfDelta = (20 - 10) / 2 = +5; grand adds padding-left 4 inside child col 2.
        // Parent col 1 floor = 10 + 5 = 15.
        // Parent col 2 = 50 + (5 + 4) + 5 = 64; grand col 1 = 64 - 5 - 4 - 5 = 50.
        // Parent col 3 = 60 + 5 + 0 = 65; grand col 2 = 65 - 5 = 60.
        // child col 1 ends at 10, gap 20 shifts child col 2 start to 30, plus grand padding-left 4 = 34.
        #expect(try frame("g1").width == 50)
        #expect(try frame("g2").width == 60)
        #expect(try frame("g2").minX - frame("g1").maxX == 20)
        #expect(try frame("g1").minX == 34)
    }

    @Test("subgrid inherits parent named areas and supports auto-fill name repeats")
    func subgridInheritedAreasAndAutoFillNames() {
        let engine = makeEngine()
        let parent = box(
            "div",
            style: [
                "display": "grid",
                "grid-template-columns": "50px 70px 60px",
                "grid-template-areas": "\"a b c\"",
            ],
            engine: engine
        )
        let sub = box(
            "div",
            style: [
                "display": "grid",
                "grid-column": "1 / 4",
                "grid-template-columns": "subgrid repeat(auto-fill, [x])",
            ],
            engine: engine,
            parent: parent
        )
        let inB = box("div", style: ["grid-column": "b", "height": "10px"], engine: engine, parent: sub)
        let byAutoFill = box(
            "div",
            style: ["grid-column": "x 3 / x 4", "height": "10px"],
            engine: engine,
            parent: sub
        )
        sub.children = [inB, byAutoFill]
        parent.children = [sub]

        _ = engine.grid(parent, width: 180, height: nil)

        #expect(inB.frame.minX == 50)
        #expect(inB.frame.width == 70)
        #expect(byAutoFill.frame.minX == 120)
        #expect(byAutoFill.frame.width == 60)
        #expect(sub.resolvedGridColumns == "[x] 50px [x] 70px [x] 60px [x]")
    }

    @Test("subgrid falls back to standalone grid under non-grid parent or out-of-flow positioning")
    func subgridFallbackWithoutParentGridOrOutOfFlow() throws {
        let engine = makeEngine()

        // Non-grid parent.
        let standalone = box(
            "div",
            style: ["display": "grid", "grid-template-columns": "subgrid"],
            engine: engine
        )
        let s1 = box("div", style: ["height": "10px"], engine: engine, parent: standalone)
        let s2 = box("div", style: ["height": "15px"], engine: engine, parent: standalone)
        standalone.children = [s1, s2]
        _ = engine.grid(standalone, width: 200, height: nil)
        #expect(s1.frame == CGRect(x: 0, y: 0, width: 200, height: 10))
        #expect(s2.frame == CGRect(x: 0, y: 10, width: 200, height: 15))
        #expect(standalone.resolvedGridColumns == "200px")

        // Out-of-flow grid child inside a positioned grid parent.
        let document = HTMLParser.parse(
            """
            <main id="parent">
              <section id="abs">
                <div id="a1"></div>
                <div id="a2"></div>
              </section>
            </main>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin: 0 }
                #parent {
                  display: grid;
                  position: relative;
                  grid-template-columns: 50px 50px;
                }
                #abs {
                  display: grid;
                  position: absolute;
                  top: 0;
                  left: 0;
                  width: 120px;
                  grid-template-columns: subgrid;
                }
                #a1, #a2 { height: 10px }
                """,
            viewport: CGSize(width: 200, height: 100)
        )
        func frame(_ id: String) throws -> CGRect {
            let node = try #require(document.descendants.first { $0["id"] == id })
            return try #require(result.frames[ObjectIdentifier(node)])
        }
        #expect(try frame("a1") == CGRect(x: 0, y: 0, width: 120, height: 10))
        #expect(try frame("a2") == CGRect(x: 0, y: 10, width: 120, height: 10))
    }

    @Test("RTL grids reverse column track order and resolve justify-content and justify-self")
    func rtlGridColumnOrderingAndAlignment() throws {
        func render(
            _ html: String,
            css: String,
            width: Double = 200
        ) -> (Node, LayoutResult) {
            let document = HTMLParser.parse(html)
            let result = LayoutEngine.render(
                document,
                css: "body{margin:0}\n" + css,
                viewport: CGSize(width: width, height: 200)
            )
            return (document, result)
        }
        func frame(_ id: String, in doc: Node, res: LayoutResult) throws -> CGRect {
            let node = try #require(doc.descendants.first { $0["id"] == id })
            return try #require(res.frames[ObjectIdentifier(node)])
        }

        // Column tracks advance right-to-left with gap preserved.
        let (orderDoc, orderRes) = render(
            "<main><div id=a></div><div id=b></div><div id=c></div></main>",
            css:
                "main{display:grid;direction:rtl;width:200px;grid-template-columns:30px 50px 20px;column-gap:10px} div{height:10px}"
        )
        #expect(try frame("a", in: orderDoc, res: orderRes) == CGRect(x: 170, y: 0, width: 30, height: 10))
        #expect(try frame("b", in: orderDoc, res: orderRes) == CGRect(x: 110, y: 0, width: 50, height: 10))
        #expect(try frame("c", in: orderDoc, res: orderRes) == CGRect(x: 80, y: 0, width: 20, height: 10))

        // Spanning items anchor their right edge at the lower column track and extend left.
        let (spanDoc, spanRes) = render(
            "<main><div id=s></div><div id=r></div></main>",
            css: """
                main{display:grid;direction:rtl;width:200px;grid-template-columns:30px 50px 20px;column-gap:10px}
                div{height:10px}
                #s{grid-column:1 / span 2}
                #r{grid-column:3}
                """
        )
        #expect(try frame("s", in: spanDoc, res: spanRes) == CGRect(x: 110, y: 0, width: 90, height: 10))
        #expect(try frame("r", in: spanDoc, res: spanRes) == CGRect(x: 80, y: 0, width: 20, height: 10))

        // justify-content distributes RTL tracks against the right start edge.
        for (justify, expectedA, expectedB) in [
            ("start", 170.0, 130.0),
            ("end", 40.0, 0.0),
            ("left", 40.0, 0.0),
            ("right", 170.0, 130.0),
            ("center", 105.0, 65.0),
            ("space-between", 170.0, 0.0),
        ] {
            let (doc, res) = render(
                "<main><div id=a></div><div id=b></div></main>",
                css:
                    "main{display:grid;direction:rtl;width:200px;grid-template-columns:30px 40px;justify-content:\(justify)} div{height:10px}"
            )
            #expect(
                try frame("a", in: doc, res: res).minX == expectedA,
                "justify-content: \(justify) track 0"
            )
            #expect(
                try frame("b", in: doc, res: res).minX == expectedB,
                "justify-content: \(justify) track 1"
            )
        }

        // Overflowing safe / space-around / space-evenly pin the right (start) edge.
        for justify in ["safe center", "safe left", "space-around", "space-evenly"] {
            let (doc, res) = render(
                "<main><div id=a></div><div id=b></div></main>",
                css:
                    "main{display:grid;direction:rtl;width:100px;grid-template-columns:80px 60px;justify-content:\(justify)} div{height:10px}"
            )
            #expect(try frame("a", in: doc, res: res).minX == 20, "overflow \(justify) track 0")
            #expect(try frame("b", in: doc, res: res).minX == -40, "overflow \(justify) track 1")
        }

        // justify-items / justify-self resolve logical start/end, self-start/self-end, and left/right.
        let (alignDoc, alignRes) = render(
            """
            <main>
              <div id=def></div>
              <div id=end></div>
              <div id=left></div>
              <div id=right></div>
              <div id=selfStart style="direction:ltr"></div>
              <div id=selfEnd style="direction:ltr"></div>
            </main>
            """,
            css: """
                main{display:grid;direction:rtl;width:600px;grid-template-columns:repeat(6, 100px);justify-items:start}
                div{width:20px;height:10px}
                #end{justify-self:end}
                #left{justify-self:left}
                #right{justify-self:right}
                #selfStart{justify-self:self-start}
                #selfEnd{justify-self:self-end}
                """,
            width: 600
        )
        #expect(try frame("def", in: alignDoc, res: alignRes).minX == 580)
        #expect(try frame("end", in: alignDoc, res: alignRes).minX == 400)
        #expect(try frame("left", in: alignDoc, res: alignRes).minX == 300)
        #expect(try frame("right", in: alignDoc, res: alignRes).minX == 280)
        #expect(try frame("selfStart", in: alignDoc, res: alignRes).minX == 100)
        #expect(try frame("selfEnd", in: alignDoc, res: alignRes).minX == 80)

        // Absolutely positioned items in an RTL grid resolve multi-column spans and auto edges
        // against the mirrored tracks (col 1 = [120..220], col 2 = [0..120]).
        let (absDoc, absRes) = render(
            """
            <main>
              <div id=span-all></div>
              <div id=auto-start></div>
              <div id=start-auto></div>
            </main>
            """,
            css: """
                main{position:relative;display:grid;direction:rtl;width:220px;height:40px;grid-template-columns:100px 120px;grid-template-rows:40px}
                div{position:absolute;inset:0;grid-row:1 / 2}
                #span-all{grid-column:1 / 3}
                #auto-start{grid-column:auto / 2}
                #start-auto{grid-column:2 / auto}
                """,
            width: 240
        )
        #expect(try frame("span-all", in: absDoc, res: absRes) == CGRect(x: 0, y: 0, width: 220, height: 40))
        #expect(
            try frame("auto-start", in: absDoc, res: absRes) == CGRect(x: 120, y: 0, width: 100, height: 40)
        )
        #expect(
            try frame("start-auto", in: absDoc, res: absRes) == CGRect(x: 0, y: 0, width: 120, height: 40)
        )
    }

    @Test("margin-trim trims margins of grid items adjacent to container edges")
    func marginTrimGrid() throws {
        func render(_ html: String, css: String, width: CGFloat = 300) -> (Node, LayoutResult) {
            let document = HTMLParser.parse(html)
            let result = LayoutEngine.render(
                document,
                css: "body{margin:0}\(css)",
                viewport: CGSize(width: width, height: 300)
            )
            return (document, result)
        }
        func frame(_ id: String, in doc: Node, res: LayoutResult) throws -> CGRect {
            let node = try #require(doc.descendants.first { $0["id"] == id })
            return try #require(res.frames[ObjectIdentifier(node)])
        }

        // 1. 3x3 grid with block + inline trimming: edge items trim only container-adjacent margins;
        // the interior cell keeps all four margins; intrinsic width reflects trimmed inline margins.
        let (gridDoc, gridRes) = render(
            """
            <main id=g>
              <div id=tl></div><div id=tc></div><div id=tr></div>
              <div id=ml></div><div id=mc></div><div id=mr></div>
              <div id=bl></div><div id=bc></div><div id=br></div>
            </main>
            """,
            css: """
                #g{display:inline-grid;grid-template-columns:auto auto auto;margin-trim:block inline}
                div{width:20px;height:10px;margin:4px 6px 8px 10px}
                """
        )
        let gBox = try frame("g", in: gridDoc, res: gridRes)
        let tl = try frame("tl", in: gridDoc, res: gridRes)
        let mc = try frame("mc", in: gridDoc, res: gridRes)
        let br = try frame("br", in: gridDoc, res: gridRes)
        // Col 0 loses left(10) -> width 20+6=26; Col 1 keeps both -> 10+20+6=36; Col 2 loses right(6) -> 10+20=30.
        // Row 0 loses top(4) -> 10+8=18; Row 1 keeps both -> 4+10+8=22; Row 2 loses bottom(8) -> 4+10=14.
        #expect(gBox.width == 92)
        #expect(gBox.height == 54)
        #expect(tl.minX - gBox.minX == 0 && tl.minY - gBox.minY == 0)
        #expect(mc.minX - gBox.minX == 36 && mc.minY - gBox.minY == 22)
        #expect(br.maxX == gBox.maxX)
        #expect(br.maxY == gBox.maxY)

        // 2. Explicit placement & spans: spanning item touching start+end trims both; non-edge span trims neither.
        let (spanDoc, spanRes) = render(
            "<main id=g><div id=full></div><div id=mid></div><div id=tail></div></main>",
            css: """
                #g{display:grid;width:150px;grid-template-columns:50px 50px 50px;margin-trim:block inline}
                div{height:20px;margin:5px 10px;justify-self:stretch}
                #full{grid-column:1 / 4;grid-row:1}
                #mid{grid-column:2 / 3;grid-row:2}
                #tail{grid-column:2 / 4;grid-row:3}
                """
        )
        #expect(try frame("full", in: spanDoc, res: spanRes) == CGRect(x: 0, y: 0, width: 150, height: 20))
        #expect(try frame("mid", in: spanDoc, res: spanRes) == CGRect(x: 60, y: 30, width: 30, height: 20))
        #expect(try frame("tail", in: spanDoc, res: spanRes) == CGRect(x: 60, y: 60, width: 90, height: 20))

        // 3. RTL grid: inline-start trims right of track 0 (rightmost); inline-end trims left of last track.
        let (rtlDoc, rtlRes) = render(
            "<main id=g><div id=a></div><div id=b></div></main>",
            css: """
                #g{display:grid;direction:rtl;width:100px;grid-template-columns:50px 50px;margin-trim:inline-start}
                div{width:20px;height:10px;margin:0 12px 0 8px}
                """
        )
        // Track 0 is [50..100] (rightmost): #a loses margin-right(12), starts at right edge -> x = 80.
        // Track 1 is [0..50] (leftmost): #b keeps margin-right(12) -> x = 50 - 12 - 20 = 18.
        #expect(try frame("a", in: rtlDoc, res: rtlRes).minX == 80)
        #expect(try frame("b", in: rtlDoc, res: rtlRes).minX == 18)

        // 4. Auto margins are preserved while non-auto edge margins are trimmed.
        let (autoDoc, autoRes) = render(
            "<main id=g><div id=a></div></main>",
            css: """
                #g{display:grid;width:100px;height:60px;grid-template-columns:100px;grid-template-rows:60px;margin-trim:block inline}
                #a{width:30px;height:20px;margin:auto 12px 10px auto}
                """
        )
        #expect(try frame("a", in: autoDoc, res: autoRes) == CGRect(x: 70, y: 40, width: 30, height: 20))
    }

    @Test(
        "RTL and opposite-direction column subgrids align MBP, tracks, line names, areas, and intrinsic sizing"
    )
    func rtlAndOppositeDirectionSubgrids() throws {
        func render(_ html: String, css: String) -> (Node, LayoutResult) {
            let document = HTMLParser.parse("<body>\(html)</body>")
            let result = LayoutEngine.render(
                document,
                css: "body{margin:0}\n" + css,
                viewport: CGSize(width: 400, height: 300)
            )
            return (document, result)
        }
        func frame(_ id: String, in doc: Node, res: LayoutResult) throws -> CGRect {
            let node = try #require(doc.descendants.first { $0["id"] == id })
            return try #require(res.frames[ObjectIdentifier(node)])
        }

        // 1. RTL parent + RTL subgrid with asymmetric right/left padding aligns internal grid line with parent.
        let (rtlSameDoc, rtlSameRes) = render(
            """
            <main id=p>
              <div id=ref0></div><div id=ref1></div>
              <section id=s><div id=c0></div><div id=c1></div></section>
            </main>
            """,
            css: """
                #p{display:grid;direction:rtl;width:300px;grid-template-columns:100px 200px;grid-template-rows:20px 20px}
                #s{display:grid;grid-column:1 / 3;grid-row:2;grid-template-columns:subgrid;padding-right:30px;padding-left:10px}
                div{height:20px}
                """
        )
        // Parent RTL tracks: track 0 = [200..300] (100px), track 1 = [0..200] (200px).
        // Subgrid subtracts padding-right(30) from track 0 -> [200..270] (70px),
        // and padding-left(10) from track 1 -> [10..200] (190px).
        #expect(
            try frame("ref0", in: rtlSameDoc, res: rtlSameRes) == CGRect(x: 200, y: 0, width: 100, height: 20)
        )
        #expect(
            try frame("ref1", in: rtlSameDoc, res: rtlSameRes) == CGRect(x: 0, y: 0, width: 200, height: 20)
        )
        #expect(
            try frame("c0", in: rtlSameDoc, res: rtlSameRes) == CGRect(x: 200, y: 20, width: 70, height: 20)
        )
        #expect(
            try frame("c1", in: rtlSameDoc, res: rtlSameRes) == CGRect(x: 10, y: 20, width: 190, height: 20)
        )

        // 2. Opposite direction (LTR parent + RTL subgrid): reverses tracks, lineNames, and swaps area -start/-end.
        let (oppDoc, oppRes) = render(
            """
            <main id=p>
              <section id=s>
                <div id=t0></div>
                <div id=t1></div>
                <div id=t2></div>
                <div id=by-line></div>
                <div id=by-area></div>
                <div id=by-area-start></div>
              </section>
            </main>
            """,
            css: """
                #p{
                  display:grid;direction:ltr;width:300px;
                  grid-template-columns:[p0] 50px [p1] 100px [p2] 150px [p3];
                  grid-template-areas:"card card side";
                }
                #s{
                  display:grid;direction:rtl;grid-column:1 / 4;
                  grid-template-columns:subgrid;
                  grid-template-rows:repeat(4, 20px);
                }
                div{height:20px}
                #t0{grid-column:1;grid-row:1}
                #t1{grid-column:2;grid-row:1}
                #t2{grid-column:3;grid-row:1}
                #by-line{grid-column:p2 / p1;grid-row:2}
                #by-area{grid-column:card;grid-row:3}
                #by-area-start{grid-column:card-start / span 1;grid-row:4}
                """
        )
        // RTL subgrid reverses [50, 100, 150] -> [150, 100, 50]:
        // local track 0 (rightmost) = [150..300] (150px), track 1 = [50..150] (100px), track 2 = [0..50] (50px).
        #expect(try frame("t0", in: oppDoc, res: oppRes) == CGRect(x: 150, y: 0, width: 150, height: 20))
        #expect(try frame("t1", in: oppDoc, res: oppRes) == CGRect(x: 50, y: 0, width: 100, height: 20))
        #expect(try frame("t2", in: oppDoc, res: oppRes) == CGRect(x: 0, y: 0, width: 50, height: 20))
        // Explicit line names move with physical lines: [p3]=line 1 (300), [p2]=line 2 (150), [p1]=line 3 (50), [p0]=line 4 (0).
        #expect(try frame("by-line", in: oppDoc, res: oppRes) == CGRect(x: 50, y: 20, width: 100, height: 20))
        // Inherited area `card` occupies physical [0..150] (tracks 2..3 in RTL); card-start is at x=150 (line 2),
        // so `card-start / span 1` places into track 2 = [50..150].
        #expect(try frame("by-area", in: oppDoc, res: oppRes) == CGRect(x: 0, y: 40, width: 150, height: 20))
        #expect(
            try frame("by-area-start", in: oppDoc, res: oppRes)
                == CGRect(x: 50, y: 60, width: 100, height: 20)
        )

        // 3. Opposite direction (RTL parent + LTR subgrid): reverses tracks back to LTR physical alignment.
        let (rtlToLtrDoc, rtlToLtrRes) = render(
            """
            <main id=p>
              <section id=s><div id=a></div><div id=b></div></section>
            </main>
            """,
            css: """
                #p{display:grid;direction:rtl;width:250px;grid-template-columns:80px 170px}
                #s{display:grid;direction:ltr;grid-column:1 / 3;grid-template-columns:subgrid;padding-left:20px;padding-right:10px}
                div{height:20px}
                """
        )
        // Parent RTL: track 0 = [170..250] (80px), track 1 = [0..170] (170px).
        // LTR subgrid reverses to [170, 80], subtracts left(20) from track 0 -> [20..170] (150px),
        // right(10) from track 1 -> [170..240] (70px).
        #expect(
            try frame("a", in: rtlToLtrDoc, res: rtlToLtrRes) == CGRect(x: 20, y: 0, width: 150, height: 20)
        )
        #expect(
            try frame("b", in: rtlToLtrDoc, res: rtlToLtrRes) == CGRect(x: 170, y: 0, width: 70, height: 20)
        )

        // 4. Intrinsic auto column sizing across nested opposite-direction subgrids (LTR -> RTL -> LTR) with MBP.
        let (nestedDoc, nestedRes) = render(
            """
            <main id=p>
              <section id=s1>
                <section id=s2>
                  <div id=left-item></div>
                  <div id=right-item></div>
                </section>
              </section>
            </main>
            """,
            css: """
                #p{display:inline-grid;direction:ltr;grid-template-columns:auto auto}
                #s1{display:grid;direction:rtl;grid-column:1 / 3;grid-template-columns:subgrid;padding-right:30px;padding-left:10px}
                #s2{display:grid;direction:ltr;grid-column:1 / 3;grid-template-columns:subgrid;padding-left:5px;padding-right:7px}
                #left-item{width:40px;height:20px}
                #right-item{width:60px;height:20px}
                """
        )
        // Left track gets 40 + 10(s1 left) + 5(s2 left) = 55; right track gets 60 + 30(s1 right) + 7(s2 right) = 97.
        // Total parent width = 152; s2 items align at x=15 (width 40) and x=55 (width 60).
        #expect(try frame("p", in: nestedDoc, res: nestedRes).width == 152)
        #expect(
            try frame("left-item", in: nestedDoc, res: nestedRes)
                == CGRect(x: 15, y: 0, width: 40, height: 20)
        )
        #expect(
            try frame("right-item", in: nestedDoc, res: nestedRes)
                == CGRect(x: 55, y: 0, width: 60, height: 20)
        )
    }

    private func makeEngine() -> Engine {
        Engine(
            viewport: CGSize(width: 400, height: 300),
            sheet: StyleSheet("", viewportWidth: 400),
            images: [:],
            fonts: FontBook(fonts: [:])
        )
    }

    private func box(_ tag: String, style: ComputedStyle = [:], engine: Engine, parent: Box? = nil) -> Box {
        Box(node: Node(tag: tag), style: style, parent: parent, engine: engine)
    }
}
