import CoreGraphics
import CSS
import DOM
import Foundation
import Testing
@testable import Layout

@Suite("CSS Grid layout")
struct GridTests {
    @Test("fixed and flexible columns share the available inline space")
    func sizesFlexibleTracks() {
        let engine = makeEngine()
        let grid = box("div", style: [
            "display": "grid", "grid-template-columns": "100px 1fr", "column-gap": "10px",
        ], engine: engine)
        let first = box("div", engine: engine, parent: grid)
        let second = box("div", engine: engine, parent: grid)
        grid.children = [first, second]

        _ = engine.grid(grid, width: 310, height: nil)

        #expect(first.frame.minX == 0)
        #expect(first.frame.width == 100)
        #expect(second.frame.minX == 110)
        #expect(second.frame.width == 200)
    }

    @Test("automatic placement fills explicit columns before implicit rows")
    func automaticPlacementCreatesRows() {
        let engine = makeEngine()
        let grid = box("div", style: [
            "display": "grid", "grid-template-columns": "50px 50px", "grid-auto-rows": "20px", "gap": "5px",
        ], engine: engine)
        let children = (0..<3).map { _ in box("div", engine: engine, parent: grid) }
        grid.children = children

        _ = engine.grid(grid, width: 105, height: nil)

        #expect(children[0].frame.origin == .zero)
        #expect(children[1].frame.minX == 55)
        #expect(children[1].frame.minY == 0)
        #expect(children[2].frame.minX == 0)
        #expect(children[2].frame.minY == 25)
    }

    @Test("spans reserve all selected tracks")
    func honorsSpanningPlacement() {
        let engine = makeEngine()
        let grid = box("div", style: [
            "display": "grid", "grid-template-columns": "repeat(3, 40px)", "column-gap": "2px", "grid-auto-rows": "20px",
        ], engine: engine)
        let span = box("div", style: ["grid-column": "1 / span 2"], engine: engine, parent: grid)
        let next = box("div", engine: engine, parent: grid)
        grid.children = [span, next]

        _ = engine.grid(grid, width: 124, height: nil)

        #expect(span.frame.width == 82)
        #expect(next.frame.minX == 84)
        #expect(next.frame.minY == 0)
    }

    @Test("repeat and minmax are expanded before flexible space distributes")
    func expandsTrackSyntax() {
        let engine = makeEngine()
        let grid = box("div", style: [
            "display": "grid", "grid-template-columns": "repeat(2, minmax(0, 1fr))", "column-gap": "8px",
        ], engine: engine)
        let left = box("div", engine: engine, parent: grid)
        let right = box("div", engine: engine, parent: grid)
        grid.children = [left, right]

        _ = engine.grid(grid, width: 208, height: nil)

        #expect(left.frame.width == 100)
        #expect(right.frame.minX == 108)
        #expect(right.frame.width == 100)
    }

    @Test("minified adjacent functional tracks retain both tracks and grow finite maxima")
    func tokenizesAdjacentFunctions() {
        let engine = makeEngine()
        let grid = box("div", style: [
            "display": "grid", "grid-template-columns": "minmax(0,1fr)minmax(15rem,20rem)",
        ], engine: engine)
        let fluid = box("div", engine: engine, parent: grid)
        let constrained = box("div", engine: engine, parent: grid)
        grid.children = [fluid, constrained]

        _ = engine.grid(grid, width: 360, height: nil)

        #expect(fluid.frame.width == 40)
        #expect(constrained.frame.minX == 40)
        #expect(constrained.frame.width == 320)
    }

    @Test("place-items centers both axes when self alignment is automatic")
    func honorsPlaceItems() {
        let engine = makeEngine()
        let grid = box("div", style: [
            "display": "grid", "grid-template-columns": "100px", "grid-template-rows": "100px", "place-items": "center",
        ], engine: engine)
        let child = box("div", style: ["width": "20px", "height": "20px"], engine: engine, parent: grid)
        grid.children = [child]

        _ = engine.grid(grid, width: 100, height: 100)

        #expect(child.frame.origin == CGPoint(x: 40, y: 40))
        #expect(child.frame.size == CGSize(width: 20, height: 20))
    }

    @Test("normal content alignment stretches automatic tracks before percentages resolve")
    func stretchesAutomaticTrackForPercentageItem() {
        let engine = makeEngine()
        let grid = box("div", style: ["display": "grid", "place-items": "center"], engine: engine)
        let child = box("div", style: ["width": "34%", "height": "20px"], engine: engine, parent: grid)
        grid.children = [child]

        _ = engine.grid(grid, width: 100, height: 100)

        #expect(child.frame.origin == CGPoint(x: 33, y: 40))
        #expect(child.frame.size == CGSize(width: 34, height: 20))
    }

    private func makeEngine() -> Engine {
        Engine(viewport: CGSize(width: 400, height: 300), sheet: StyleSheet("", viewportWidth: 400), images: [:], fonts: FontBook(fonts: [:]))
    }

    private func box(_ tag: String, style: [String: String] = [:], engine: Engine, parent: Box? = nil) -> Box {
        Box(node: Node(tag: tag), style: style, parent: parent, engine: engine)
    }
}
