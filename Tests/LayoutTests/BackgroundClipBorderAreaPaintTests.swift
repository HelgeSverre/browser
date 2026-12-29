import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

struct BackgroundClipBorderAreaPaintTests {
    private func paint(_ declarations: String, on selector: String = "div") -> [DrawCommand] {
        LayoutEngine.render(
            HTMLParser.parse("<!doctype html><body><div></div></body>"),
            css: "body { margin:0 } div { width:40px; height:20px } \(selector) { \(declarations) }",
            viewport: CGSize(width: 120, height: 80)
        ).displayList.commands
    }

    @Test func roundedBorderAndIndependentLowerLayer() {
        let commands = paint(
            """
            border:6px solid transparent; border-radius:12px;
            background:linear-gradient(red,blue) border-area, lime border-box;
            """
        )
        enum Clip { case outer, hole, other }
        var clip: [Clip] = []
        var gradientInRing = false
        var greenBelow = false
        for command in commands {
            switch command {
            case .clip(let rect, let radii):
                clip.append(
                    rect == CGRect(x: 0, y: 0, width: 52, height: 32) && radii == CornerRadii(12)
                        ? .outer : .other
                )
            case .clipOut(let rect, let radii):
                clip.append(
                    rect == CGRect(x: 6, y: 6, width: 40, height: 20) && radii == CornerRadii(6)
                        ? .hole : .other
                )
            case .restore: _ = clip.popLast()
            case .fill(_, let color, _) where color.y == 1 && color.x == 0: greenBelow = !clip.contains(.hole)
            case .gradient: gradientInRing = clip.contains(.outer) && clip.contains(.hole)
            default: break
            }
        }
        #expect(gradientInRing && greenBelow)
        #expect(clip.isEmpty)
    }

    @Test func emptyBorderAndCanvas() {
        func redFills(_ selector: String) -> [CGRect] {
            paint("background-color:red; background-clip:border-area", on: selector).compactMap {
                if case .fill(let rect, let color, _) = $0, color.x == 1 && color.y == 0 { return rect }
                return nil
            }
        }
        #expect(redFills("div").isEmpty)
        #expect(redFills("html").contains(CGRect(x: 0, y: 0, width: 120, height: 80)))
        #expect(redFills("body").contains(CGRect(x: 0, y: 0, width: 120, height: 80)))
    }
}
