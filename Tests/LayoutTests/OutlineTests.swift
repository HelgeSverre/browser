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
                if case .opacityGroup(_, _, let children) = command { return children }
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

    @Test func longhandsAndWrappedInlineFragmentsProduceSeparateSolidOutlines() throws {
        let document = HTMLParser.parse("<body><a href='/go'><span>several wrapping words</span></a></body>")
        let result = LayoutEngine.render(
            document,
            css:
                "body { margin:0; font:16px/20px monospace } a { outline-style:solid; outline-width:thin; outline-color:rebeccapurple; outline-offset:0 }",
            viewport: CGSize(width: 75, height: 90)
        )
        let outlines = result.displayList.commands.compactMap { command -> CGRect? in
            if case .stroke(let rect, let color, let width, _) = command,
                color == Color(0.4, 0.2, 0.6, 1), width == 1
            {
                return rect
            }
            return nil
        }
        #expect(outlines.count > 1)
        #expect(Set(outlines.map(\.minY)).count == outlines.count)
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
        #expect(!result.overridesNativeFocus.contains(id("dashed")))
        #expect(!result.overridesNativeFocus.contains(id("color")))
    }
}
