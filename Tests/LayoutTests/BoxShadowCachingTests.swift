import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("Box shadow resolution")
struct BoxShadowCachingTests {
    @Test func changingStyleOrLengthContextReplacesTheCachedShadow() throws {
        let document = HTMLParser.parse("<main></main>")
        let engine = Engine(
            viewport: CGSize(width: 100, height: 80),
            sheet: StyleSheet(author: "", userAgent: userAgentCSS, viewportWidth: 100),
            images: [:],
            fonts: FontBook(fonts: [:])
        )
        let node = try #require(document.descendants.first { $0.tag == "main" })
        let box = Box(
            node: node,
            style: ["box-shadow": "1vw 3px currentcolor"],
            parent: nil,
            engine: engine
        )
        let rect = CGRect(x: 1, y: 2, width: 30, height: 20)
        let first = box.shadows(in: rect, radii: .zero)
        #expect(first == box.shadows(in: rect, radii: .zero))
        #expect(first.first?.offset == CGSize(width: 1, height: 3))

        box.viewport.width = 200
        let resized = box.shadows(in: rect, radii: .zero)
        #expect(resized.first?.offset == CGSize(width: 2, height: 3))

        box.color = Color(0, 0, 1, 1)
        let recolored = box.shadows(in: rect, radii: .zero)
        #expect(recolored.first?.color == Color(0, 0, 1, 1))

        box.style["box-shadow"] = "5px 7px red"
        box.styleGeneration &+= 1
        let replacement = box.shadows(in: rect, radii: .zero)
        #expect(replacement != recolored)
        #expect(replacement.first?.offset == CGSize(width: 5, height: 7))
        #expect(replacement.first?.color == Color(1, 0, 0, 1))
    }
}
