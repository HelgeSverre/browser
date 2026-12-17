import AppKit
import Testing

@testable import Interface

@Suite("Icons are drawn inside their box")
struct IconTests {
    @Test(arguments: Icon.allCases)
    func outlineStaysInsideTheBox(icon: Icon) {
        let bounds = icon.path.boundingBoxOfPath
        #expect(!icon.path.isEmpty)
        #expect(bounds.minX >= 0 && bounds.minY >= 0 && bounds.maxX <= Icon.box && bounds.maxY <= Icon.box)
        #expect(bounds.width > 6 || bounds.height > 6)
        // A stroke of the icon's width still fits.
        #expect(bounds.insetBy(dx: -icon.lineWidth / 2, dy: -icon.lineWidth / 2).minX >= 0)
    }

    @Test func pathDataFollowsTheSVGRules() {
        func bounds(_ data: String) -> CGRect { PathData.path(data).boundingBoxOfPath }
        func close(_ rect: CGRect, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> Bool {
            abs(rect.minX - x) < 0.01 && abs(rect.minY - y) < 0.01 && abs(rect.width - width) < 0.01
                && abs(rect.height - height) < 0.01
        }
        // Relative lines, with a sign or a second decimal point starting the next number.
        #expect(close(bounds("M2 3l4-1 .5.5"), 2, 2, 4.5, 1))
        // Horizontal and vertical runs in both cases, and a closed shape.
        #expect(close(bounds("M4 5h16v14H4z"), 4, 5, 16, 14))
        // Two half arcs make a whole circle around (11, 11).
        #expect(close(bounds("M11 4a7 7 0 1 0 0 14 7 7 0 0 0 0-14z"), 4, 4, 14, 14))
        // A sweep of one bulges to the right of a downward chord, and flags may touch.
        let bulge = bounds("M16 9a4 4 0 010 6")
        #expect(bulge.minX >= 16 - 0.01 && bulge.maxX > 17 && bulge.maxX < 18)
        // A cubic curve ends where it says.
        #expect(PathData.path("M0 0c0 4 4 8 8 8").currentPoint == CGPoint(x: 8, y: 8))
    }

    @Test func scaledPathFlipsForALayer() {
        let bounds = Icon.back.path(side: 12).boundingBoxOfPath
        // "M15 5l-7 7 7 7" spans x 8 to 15 and y 5 to 19 of 24.
        #expect(bounds == CGRect(x: 4, y: 2.5, width: 3.5, height: 7))
    }
}
