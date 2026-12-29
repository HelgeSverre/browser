import CoreGraphics
import Graphics
import HTML
import Testing

@testable import Layout

struct HTMLSVGFilterFeImageFragmentTests {
    private func ink(
        _ target: String,
        primitive: String = "<feImage href='#source'/>",
        units: String = "userSpaceOnUse",
        property: String = "filter"
    ) throws -> CGRect {
        let document = HTMLParser.parse(
            """
            <svg width="0" height="0"><defs>
            \(target)
            <filter id="f" x="0%" y="0%" width="100%" height="100%" primitiveUnits="\(units)">\(primitive)</filter>
            </defs></svg><div></div>
            """
        )
        let css = """
            body { margin:0 }
            div { position:absolute; top:0; left:0; width:80px; height:40px; background:blue; \(property):url(#f) }
            .paint { fill:red }
            """
        let box = CGRect(x: 0, y: 0, width: 80, height: 40)
        let list = LayoutEngine.render(document, css: css, viewport: box.size).displayList
        let graphs = list.commands.compactMap { command -> SVGFilterGraph? in
            guard case .group(_, let effects, _) = command else { return nil }
            let filters = property == "filter" ? effects.filters : effects.backdrop?.filters ?? []
            guard case .svgFilter(let graph) = filters.first else { return nil }
            return graph
        }
        let graph = try #require(graphs.first)
        var pixels = [SIMD4<Float>](repeating: .zero, count: 80 * 40)
        graph.evaluate(
            buffer: &pixels,
            width: 80,
            height: 40,
            surfaceBounds: box,
            referenceBox: box,
            userOrigin: .zero,
            scale: 1
        )
        var ink = CGRect.null
        for (index, pixel) in pixels.enumerated() where pixel.w > 0.5 {
            #expect(pixel.x > 0.9 && pixel.y < 0.1 && pixel.z < 0.1)
            ink = ink.union(CGRect(x: index % 80, y: index / 80, width: 1, height: 1))
        }
        return ink
    }

    @Test func translatedShapeIsClippedByThePrimitive() throws {
        let shape =
            "<g id='source' transform='translate(8 0)'><rect class='paint' x='4' y='6' width='40' height='32'/></g>"
        for property in ["filter", "backdrop-filter"] {
            let result = try ink(
                shape,
                primitive: "<feImage href='#source' x='8' width='32' height='40'/>",
                property: property
            )
            #expect(result == CGRect(x: 20, y: 6, width: 20, height: 32))
        }
    }

    @Test func fractionalCoordinatesUseTheFilteredBox() throws {
        let result = try ink(
            "<rect id='source' fill='red' x='.25' y='.5' width='.5' height='.25'/>",
            units: "objectBoundingBox"
        )
        #expect(result == CGRect(x: 20, y: 20, width: 40, height: 10))
    }

    @Test func viewportUsesItsOwnAspectRatio() throws {
        for (aspect, expected) in [
            ("xMidYMid meet", CGRect(x: 20, y: 0, width: 40, height: 40)),
            ("none", CGRect(x: 0, y: 0, width: 80, height: 40)),
        ] {
            let result = try ink(
                "<svg id='source' viewBox='0 0 10 10' preserveAspectRatio='\(aspect)'><rect class='paint' width='10' height='10'/></svg>"
            )
            #expect(result == expected)
        }
    }

    @Test func repeatedReferencesKeepSeparateClips() throws {
        let result = try ink(
            "<rect id='source' fill='red' x='4' width='12' height='8'/>",
            primitive: """
                <feImage href='#source' x='-10' width='1000' result='a'/>
                <feImage href='#source' x='40' width='8' result='b'/>
                <feMerge><feMergeNode in='a'/><feMergeNode in='b'/></feMerge>
                """
        )
        #expect(result == CGRect(x: 0, y: 0, width: 48, height: 8))
    }

    @Test func unusableTargetsAreTransparent() throws {
        for target in [
            "", "<rect id='source' display='none' width='40' height='30'/>",
            "<use id='source' href='#source'/>",
        ] {
            #expect(try ink(target).isNull)
        }
    }
}
