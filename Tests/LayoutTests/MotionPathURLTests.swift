import CoreGraphics
import DOM
import HTML
import Testing

@testable import Layout

@Suite("Motion along SVG references")
struct MotionPathURLTests {
    private func anchor(_ shape: String, _ distance: String) -> CGPoint? {
        let document = HTMLParser.parse(
            """
            <svg style="display:none"><defs>\(shape)</defs></svg><div></div>
            """
        )
        let css = """
            body { margin:0 }
            div { width:20px; height:20px; background:red; offset:url('#Route') \(distance) 0deg }
            """
        let engine = LayoutEngine(
            document,
            css: css,
            viewport: CGSize(width: 300, height: 300),
            images: [:],
            fonts: [:]
        )
        guard let target = document.descendants.first(where: { $0.tag == "div" }),
            let rect = engine.clientBoxes(scroll: 0)[ObjectIdentifier(target)]?.rects.first
        else { return nil }
        return CGPoint(x: rect.midX, y: rect.midY)
    }

    @Test func transformedPathLength() throws {
        let path = "<path id='Route' d='M0 0 H100' pathLength='10' transform='translate(5 20) scale(2)'/>"
        let point = try #require(anchor(path, "calc(25% + 2px)"))
        #expect(abs(point.x - 95) < 0.1)
        #expect(abs(point.y - 20) < 0.1)
    }

    @Test func openEndsClamp() {
        for shape in ["<line id='Route' x1='5' x2='45'/>", "<polyline id='Route' points='5,0 45,0'/>"] {
            #expect(anchor(shape, "-25%") == CGPoint(x: 5, y: 0))
            #expect(anchor(shape, "125%") == CGPoint(x: 45, y: 0))
        }
    }

    @Test func closedContoursWrap() throws {
        for shape in [
            "<rect id='Route' width='40' height='40'/>",
            "<polygon id='Route' points='0,0 40,0 40,40 0,40'/>",
            "<path id='Route' d='M0 0 H40 V40 H0 Z'/>",
            "<circle id='Route' cx='20' cy='20' r='20'/>",
            "<ellipse id='Route' cx='20' cy='20' rx='18' ry='15'/>",
        ] {
            let midpoint = try #require(anchor(shape, "50%"))
            #expect(midpoint != anchor(shape, "0%"))
            for distance in ["-50%", "150%"] {
                let point = try #require(anchor(shape, distance))
                #expect(abs(point.x - midpoint.x) < 0.1)
                #expect(abs(point.y - midpoint.y) < 0.1)
            }
        }
    }

    @Test func invalidTargetsHaveNoEffect() {
        for shape in ["<path id='route' d='M0 0 H100'/>", "<g id='Route'/>", ""] {
            #expect(anchor(shape, "50%") == CGPoint(x: 10, y: 10))
        }
    }
}
