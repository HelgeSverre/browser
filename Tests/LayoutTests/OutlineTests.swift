import CoreGraphics
import DOM
import Graphics
import HTML
import Layout
import Testing

@Suite("CSS outlines")
struct OutlineTests {
    @Test func shorthandPaintsOutsideABlockWithoutChangingItsGeometry() throws {
        let document = HTMLParser.parse("<body><button>Action</button></body>")
        let ordinary = LayoutEngine.render(
            document,
            css: "body { margin:0 } button { width:40px; height:20px }",
            viewport: CGSize(width: 80, height: 60)
        )
        let outlined = LayoutEngine.render(
            document,
            css:
                "body { margin:0 } button { width:40px; height:20px; color:#102030; outline:2px solid currentColor; outline-offset:3px }",
            viewport: CGSize(width: 80, height: 60)
        )
        #expect(outlined.contentHeight == ordinary.contentHeight)
        let outline = try #require(
            outlined.displayList.commands.last { command in
                if case .stroke(_, let color, let width, _) = command {
                    return color == Color(Float(16) / 255, Float(32) / 255, Float(48) / 255, 1) && width == 2
                }
                return false
            }
        )
        guard case .stroke(let rect, _, _, _) = outline else {
            Issue.record()
            return
        }
        let button = try #require(document.descendants.first { $0.tag == "button" })
        let buttonRect = try #require(ordinary.frames[ObjectIdentifier(button)])
        #expect(rect == buttonRect.insetBy(dx: -5, dy: -5))
    }

    @Test func blockOutlineFollowsBorderBoxAndAncestorOpacity() throws {
        let document = HTMLParser.parse("<section><a href='/path'>Text</a></section>")
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:10px }
                section { opacity:0.5 }
                a { display:block; height:32px; width:105px; outline:2px solid red }
                """,
            viewport: CGSize(width: 170, height: 90)
        )
        let link = try #require(result.links.first)
        let children = try #require(
            result.displayList.commands.compactMap { command -> [DrawCommand]? in
                if case .group(_, _, let children) = command { return children }
                return nil
            }.first
        )
        #expect(
            children.contains {
                if case .stroke(let rect, _, 2, _) = $0 { return rect == link.rect.insetBy(dx: -2, dy: -2) }
                return false
            }
        )
    }

    @Test func longhandsAndWrappedInlineFragmentsProduceJoinedSolidOutline() throws {
        let document = HTMLParser.parse("<body><a href='/go'><span>several wrapping words</span></a></body>")
        let result = LayoutEngine.render(
            document,
            css:
                "body { margin:0; font:16px/20px monospace } a { outline-style:solid; outline-width:thin; outline-color:rebeccapurple; outline-offset:0 }",
            viewport: CGSize(width: 75, height: 90)
        )
        let color = Color(0.4, 0.2, 0.6, 1)
        let slabs = result.displayList.commands.compactMap { command -> CGRect? in
            if case .fill(let rect, let fillColor, _) = command, fillColor == color {
                return rect
            }
            return nil
        }
        #expect(!slabs.isEmpty)
        // Wrapped solid outline uses disjoint perimeter slabs instead of per-fragment stroke boxes.
        #expect(
            !result.displayList.commands.contains {
                if case .stroke(_, let strokeColor, _, _) = $0 { return strokeColor == color }
                return false
            }
        )
        // No two emitted slabs overlap.
        for i in 0..<slabs.count {
            for j in (i + 1)..<slabs.count {
                #expect(slabs[i].intersection(slabs[j]).isEmpty)
            }
        }
        // Single-line inline still emits one stroke box.
        let single = LayoutEngine.render(
            HTMLParser.parse("<body><span>short</span></body>"),
            css: "body { margin:0; font:16px/20px monospace } span { outline:1px solid rebeccapurple }",
            viewport: CGSize(width: 200, height: 50)
        )
        let singleStrokes = single.displayList.commands.filter {
            if case .stroke(_, let strokeColor, 1, _) = $0 { return strokeColor == color }
            return false
        }
        #expect(singleStrokes.count == 1)
    }

    @Test func noneAndZeroWidthDoNotPaint() {
        let document = HTMLParser.parse("<body><div>Value</div></body>")
        for value in ["none", "0 solid red"] {
            let result = LayoutEngine.render(
                document,
                css: "body { margin:0 } div { outline:\(value) }",
                viewport: CGSize(width: 80, height: 40)
            )
            #expect(
                !result.displayList.commands.contains {
                    if case .stroke = $0 { return true }
                    return false
                }
            )
        }
    }

    @Test func onlyVisibleSupportedOutlinesOverrideTheNativeFocusRing() {
        let document = HTMLParser.parse(
            "<body><button id=solid>One</button><button id=none>Two</button><button id=dashed>Three</button><button id=color>Four</button></body>"
        )
        let result = LayoutEngine.render(
            document,
            css: """
                #solid { outline:solid red }
                #none { outline:none }
                #dashed { outline:2px dashed red }
                #color { outline-color:red }
                """,
            viewport: CGSize(width: 200, height: 50)
        )
        func id(_ value: String) -> ObjectIdentifier {
            ObjectIdentifier(document.descendants.first { $0["id"] == value }!)
        }
        #expect(result.overridesNativeFocus.contains(id("solid")))
        #expect(result.overridesNativeFocus.contains(id("none")))
        #expect(result.overridesNativeFocus.contains(id("dashed")))
        #expect(!result.overridesNativeFocus.contains(id("color")))
    }

    @Test func allBorderStylesPaintDistinctly() {
        func commands(for style: String, width: String = "6px", color: String = "#808080") -> [DrawCommand] {
            LayoutEngine.render(
                HTMLParser.parse("<body><div></div></body>"),
                css: "body { margin:0 } div { width:40px; height:40px; border:\(width) \(style) \(color) }",
                viewport: CGSize(width: 80, height: 80)
            ).displayList.commands
        }
        // Double >= 3px draws two separate strokes; < 3px falls back to one solid stroke.
        let doubleStrokes = commands(for: "double").compactMap { command -> (CGRect, Double)? in
            if case .stroke(let rect, _, let width, _) = command { return (rect, width) }
            return nil
        }
        #expect(doubleStrokes.count == 2)
        #expect(doubleStrokes[0].1 == 2 && doubleStrokes[1].1 == 2)
        #expect(doubleStrokes[1].0 == doubleStrokes[0].0.insetBy(dx: 4, dy: 4))

        let thinDouble = commands(for: "double", width: "2px").filter {
            if case .stroke = $0 { return true }
            return false
        }
        #expect(thinDouble.count == 1)

        // Groove/ridge draw two concentric shaded rings with opposite shading; inset/outset draw one.
        func topStripColor(_ commands: [DrawCommand]) -> Color? {
            commands.compactMap { command -> Color? in
                if case .fill(let rect, let color, _) = command, rect.minY == 0, rect.width < 80 {
                    return color
                }
                return nil
            }.first
        }
        let inset = commands(for: "inset")
        let outset = commands(for: "outset")
        #expect(topStripColor(inset) != topStripColor(outset))

        let groove = commands(for: "groove")
        let ridge = commands(for: "ridge")
        #expect(groove.count > inset.count)
        #expect(topStripColor(groove) == topStripColor(inset))
        #expect(topStripColor(ridge) == topStripColor(outset))

        // Black and white remain visibly shaded on inset borders.
        let blackInsetTop = topStripColor(commands(for: "inset", color: "#000000"))
        let blackOutsetTop = topStripColor(commands(for: "outset", color: "#000000"))
        #expect(blackInsetTop != blackOutsetTop)
        let whiteInsetTop = topStripColor(commands(for: "inset", color: "#ffffff"))
        let whiteOutsetTop = topStripColor(commands(for: "outset", color: "#ffffff"))
        #expect(whiteInsetTop != whiteOutsetTop)
    }

    @Test func allOutlineStylesPaintDistinctlyAndSupportInline() {
        func commands(for style: String, width: String = "6px") -> [DrawCommand] {
            Array(
                LayoutEngine.render(
                    HTMLParser.parse("<body><div></div></body>"),
                    css:
                        "body { margin:0 } div { margin:16px; width:40px; height:40px; outline:\(width) \(style) #808080 }",
                    viewport: CGSize(width: 100, height: 100)
                ).displayList.commands.dropFirst()
            )
        }
        let solid = commands(for: "solid")
        let dotted = commands(for: "dotted")
        let dashed = commands(for: "dashed")
        let double = commands(for: "double")
        let groove = commands(for: "groove")
        let ridge = commands(for: "ridge")
        let inset = commands(for: "inset")
        let outset = commands(for: "outset")
        let auto = commands(for: "auto")

        func topColor(_ commands: [DrawCommand]) -> Color? {
            commands.compactMap { command -> Color? in
                if case .fill(let rect, let color, _) = command, rect.minY == 10 { return color }
                return nil
            }.first
        }
        #expect(solid.count == 1)
        #expect(dotted.count > 4)
        #expect(dashed.count > 4)
        #expect(double.count == 2)
        #expect(groove.count > inset.count)
        #expect(ridge.count > outset.count)
        #expect(topColor(inset) != topColor(outset))
        #expect(topColor(groove) != topColor(ridge))
        #expect(auto.count == 2)
        let autoColors = auto.compactMap { command -> Color? in
            if case .stroke(_, let color, _, _) = command { return color }
            return nil
        }
        #expect(autoColors.count == 2)
        #expect(autoColors[0].w < autoColors[1].w)

        // Inline non-solid outline paints across wrapped fragments.
        let inlineResult = LayoutEngine.render(
            HTMLParser.parse("<body><span>alpha beta gamma delta</span></body>"),
            css:
                "body { margin:0; font:16px/20px monospace } span { outline:2px dashed #ff0000 }",
            viewport: CGSize(width: 80, height: 100)
        )
        let dashYs = Set(
            inlineResult.displayList.commands.compactMap { command -> CGFloat? in
                if case .fill(let rect, Color(1, 0, 0, 1), _) = command { return rect.minY }
                return nil
            }
        )
        #expect(dashYs.count > 2)
    }
}
