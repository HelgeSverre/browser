import Testing

@testable import CSS
@testable import DOM

struct BackgroundClipBorderAreaTests {
    @Test func onlyBackgroundClipsAcceptBorderArea() {
        let node = Node(tag: "div")
        func style(_ declaration: String) -> ComputedStyle {
            StyleSheet("div { \(declaration) }", viewportWidth: 100).style(for: node)
        }
        let single = style("background: red BORDER-AREA")
        #expect(single["background-origin"] == "padding-box")
        #expect(single["background-clip"] == "border-area")
        let layers = style("background: none content-box border-area, blue padding-box")
        #expect(layers["background-origin"] == "content-box, padding-box")
        #expect(layers["background-clip"] == "border-area, padding-box")
        #expect(
            style("background-clip: BORDER-AREA, content-box")["background-clip"]
                == "border-area, content-box"
        )
        for name in ["mask-clip", "mask-origin", "background-origin"] {
            #expect(style("\(name): content-box; \(name): border-area")[name] == "content-box")
        }
        #expect(style("mask:none border-area")["mask-clip"] == nil)
        #expect(style("background:red border-area border-area")["background-color"] == nil)
    }
}
