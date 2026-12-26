import CSS
import CoreGraphics
import DOM
import HTML
import Testing

@testable import Layout

@Suite("Style Keywords and Anchor Overrides")
struct StyleKeywordsTests {
    @Test("Box.blockifyDisplay preserves unrecognized display strings and updates computed flags")
    func blockifyDisplayPreservesUnknown() {
        let doc = HTMLParser.parse("<div id=a></div><div id=b></div>")
        let layout = LayoutEngine(
            doc,
            css: "#a { display: inline-flex; } #b { display: inline; }",
            viewport: CGSize(width: 200, height: 100),
            images: [:],
            fonts: [:]
        )
        var found: [String: Box] = [:]
        func visit(_ box: Box) {
            if let id = box.node["id"] { found[id] = box }
            box.children.forEach(visit)
        }
        visit(layout.root)
        let boxA = found["a"]!
        let boxB = found["b"]!
        #expect(boxA.display == "inline-flex")
        #expect(boxA.isFlex)
        boxA.blockifyDisplay()
        #expect(boxA.display == "flex")
        #expect(boxA.isFlex)

        boxB.display = "run-in"
        #expect(boxB.displayKind == .other)
        boxB.blockifyDisplay()
        #expect(boxB.display == "run-in")
    }
    @Test("Display parsing, normalization, and classification")
    func displayParsingAndClassification() {
        #expect(Display(nil) == .inline)
        #expect(Display("NONE") == .none)
        #expect(Display("  inline-flex \n") == .inlineFlex)
        #expect(Display("TABLE-ROW-GROUP") == .tableRowGroup)
        #expect(Display("unknown-display") == .other)

        #expect(Display.flex.isFlex)
        #expect(Display.inlineFlex.isFlex)
        #expect(!Display.grid.isFlex)
        #expect(Display.grid.isGrid)
        #expect(Display.inlineGrid.isGrid)
        #expect(Display.table.isTable)
        #expect(Display.inlineTable.isTable)
        #expect(Display.tableCell.isTablePart)
        #expect(!Display.table.isTablePart)
        #expect(Display.inline.isInlineLevel)
        #expect(Display.inlineBlock.isInlinePrefixed)
        #expect(!Display.inline.isInlinePrefixed)
        #expect(Display.flowRoot.isBlockAlignableContainer)
        #expect(!Display.flex.isBlockAlignableContainer)

        #expect(Display.inline.blockified == .block)
        #expect(Display.inlineTable.blockified == .table)
        #expect(Display.inlineFlex.blockified == .flex)
        #expect(Display.inlineGrid.blockified == .grid)
        #expect(Display.inlineBlock.blockified == .inlineBlock)
        #expect(Display.block.rawKeyword == "block")
    }

    @Test("Core keyword enums normalize ASCII case, trim whitespace, and fall back safely")
    func coreKeywordEnums() {
        #expect(TextDirection("  RTL ") == .rtl)
        #expect(TextDirection("RTL").isRTL)
        #expect(TextDirection("bogus") == .ltr)

        #expect(WritingMode("VERTICAL-RL").isVertical)
        #expect(WritingMode("sideways-rl").isBlockRightToLeft)
        #expect(WritingMode("sideways-lr").isSidewaysLR)
        #expect(!WritingMode("invalid").isVertical)

        #expect(Visibility("HIDDEN").isHidden)
        #expect(Visibility("  Collapse ").isHidden)
        #expect(!Visibility("visible").isHidden)
        #expect(Visibility("bogus") == .visible)

        #expect(OverflowMode("SCROLL").scrolls)
        #expect(OverflowMode("auto").isScrollContainerAxis)
        #expect(OverflowMode("hidden").clips)
        #expect(OverflowMode("clip").clips)
        #expect(!OverflowMode("clip").isScrollContainerAxis)
        #expect(OverflowMode("bogus") == .visible)

        #expect(FloatSide("inline-start").isFloating)
        #expect(!FloatSide("bogus").isFloating)
        #expect(ClearSide("BOTH") == .both)
        #expect(ClearSide("inline-end") == .inlineEnd)

        #expect(BoxSizing("BORDER-BOX").isBorderBox)
        #expect(!BoxSizing("content-box").isBorderBox)
        #expect(ContainerType("  INLINE-SIZE ").isQueryContainer)
        #expect(!ContainerType("inline-size").isSizeContainer)
        #expect(ContainerType("size").isSizeContainer)

        #expect(FlexDirection("COLUMN-REVERSE").isColumn)
        #expect(FlexDirection("column-reverse").isReversed)
        #expect(FlexWrap("WRAP-REVERSE").wraps)
        #expect(FlexWrap("wrap-reverse").isReversed)
        #expect(PointerEvents("visiblePainted") == .visiblePainted)
        #expect(BackgroundBox("content-box") == .contentBox)
        #expect(BackgroundBox("invalid", default: .paddingBox) == .paddingBox)
        #expect(MixBlendMode("color-dodge") == .colorDodge)
        #expect(Appearance("NONE") == .none)
        #expect(ResizeMode("BOTH") == .both)
        #expect(ScrollBehavior("SMOOTH") == .smooth)
        #expect(RubyAlign("START") == .start)
        #expect(RubyAlign("  center ") == .center)
        #expect(RubyAlign("SPACE-BETWEEN") == .spaceBetween)
        #expect(RubyAlign("space-around") == .spaceAround)
        #expect(RubyAlign("bogus") == .spaceAround)
        #expect(RubyPosition("UNDER") == .under)
        #expect(RubyPosition("over") == .over)
        #expect(RubyPosition("bogus") == .over)
    }

    @Test("BoxAlignment parses typed position and safe/unsafe modifiers")
    func boxAlignmentParsing() {
        let safeCenter = BoxAlignment("  SAFE  center ")
        #expect(safeCenter.kind == .center)
        #expect(safeCenter.isSafe)
        #expect(!safeCenter.isUnsafe)
        #expect(safeCenter.ignoresReversal(free: -10))
        #expect(!safeCenter.ignoresReversal(free: 10))

        let unsafeEnd = BoxAlignment("UNSAFE flex-end")
        #expect(unsafeEnd.kind == .flexEnd)
        #expect(unsafeEnd.isUnsafe)
        #expect(!unsafeEnd.ignoresReversal(free: -10))

        let firstBaseline = BoxAlignment("first baseline")
        #expect(firstBaseline.kind == .firstBaseline)

        let unknown = BoxAlignment("custom-alignment")
        #expect(unknown.kind == .other)
        #expect(unknown.position == "custom-alignment")
    }

    @Test("AnchorLayoutOverride precedence distinguishes explicit nil from absent keys")
    func anchorLayoutOverridePrecedence() {
        let base: ComputedStyle = [
            "left": "10px",
            "right": "20px",
            "top": "30px",
        ]
        let override = AnchorLayoutOverride(
            area: CGRect(x: 0, y: 0, width: 100, height: 50),
            properties: [
                "left": "40px",
                "right": nil,
            ]
        )
        #expect(override.value(for: "left", in: base) == "40px")
        #expect(override.value(for: "right", in: base) == nil)
        #expect(override.string(for: "right", in: base) == "")
        #expect(override.value(for: "top", in: base) == "30px")
        #expect(override.value(for: "bottom", in: base) == nil)
    }

    @Test("Edges conforms to Equatable")
    func edgesEquatable() {
        #expect(Edges(top: 1, right: 2, bottom: 3, left: 4) == Edges(top: 1, right: 2, bottom: 3, left: 4))
        #expect(Edges(top: 1, right: 2, bottom: 3, left: 4) != Edges(top: 1, right: 2, bottom: 3, left: 5))
    }
}
