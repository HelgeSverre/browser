import CoreGraphics
import DOM
import Layout
import Testing

@Suite("CSS float and clearance layout")
struct FloatLayoutTests {
    @Test("auto margins divide free space after sizing", arguments: [125, 200, 325])
    func horizontalMargins(available: Int) throws {
        let fixture = fixture([
            ("middle", "width:160px; margin:0 auto; height:10px"),
            ("end", "max-width:100px; margin-left:auto; margin-right:10px; height:10px"),
            ("start", "width:55px; margin-left:17px; margin-right:auto; height:10px"),
            ("grid", "display:table; width:70px; margin-inline:auto; height:2px"),
        ], containerStyle: "width:\(available)px")
        let result = render(fixture)
        let container = frame(fixture.container, result)
        func offset(_ name: String) throws -> Double {
            frame(try #require(fixture.nodes[name]), result).minX - container.minX
        }
        #expect(try offset("middle") == max(0, (container.width - 160) / 2))
        #expect(try offset("end") == container.width - 110)
        #expect(try offset("start") == 17)
        #expect(try offset("grid") == (container.width - 70) / 2)
    }

    @Test("opposing floats occupy the same available line and clear both advances below the tallest")
    func opposingFloatsAndClearBoth() {
        let fixture = fixture([
            ("left", "float:left; width:40px; height:30px"),
            ("right", "float:right; width:50px; height:45px"),
            ("clear", "clear:both; height:10px"),
        ])
        let result = render(fixture)
        let container = frame(fixture.container, result)
        let left = frame(fixture.nodes["left"]!, result)
        let right = frame(fixture.nodes["right"]!, result)
        let clear = frame(fixture.nodes["clear"]!, result)

        #expect(left.minY == right.minY)
        #expect(left.minX == container.minX)
        #expect(right.maxX == container.maxX)
        #expect(clear.minY - container.minY == 45)
    }

    @Test("a normal block is constrained to the open span beside a left float")
    func blockBesideLeftFloat() {
        let fixture = fixture([
            ("float", "float:left; width:60px; height:40px"),
            ("content", "height:12px"),
        ])
        let result = render(fixture)
        let container = frame(fixture.container, result)
        let floated = frame(fixture.nodes["float"]!, result)
        let content = frame(fixture.nodes["content"]!, result)

        #expect(content.minX - container.minX == 60)
        #expect(content.width == 140)
        #expect(content.minY == floated.minY)
    }

    @Test("automatic-width floats use the shrink-to-fit width of their contents")
    func autoWidthFloat() {
        let fixture = fixture([
            ("float", "float:left"),
            ("inner", "width:70px; height:8px"),
        ], structure: [("float", ["inner"])])
        let result = render(fixture)
        #expect(frame(fixture.nodes["float"]!, result).width == 70)
    }

    @Test("an inline-level floated element is blockified and removed from inline flow")
    func inlineFloatBlockification() {
        let document = Node(tag: "#document")
        let body = Node(tag: "body")
        let container = Node(tag: "div", attributes: ["id": "container"])
        let floated = Node(tag: "span", attributes: ["id": "floated"])
        let following = Node(tag: "div", attributes: ["id": "following"])
        document.append(body)
        body.append(container)
        container.append(floated)
        container.append(following)
        let css = """
        #container { width: 120px }
        #floated { display:inline; float:left; width:30px; height:20px }
        #following { height:10px }
        """
        let result = LayoutEngine.render(document, css: css, viewport: CGSize(width: 300, height: 100))
        let containerFrame = frame(container, result)
        let floatFrame = frame(floated, result)
        let followingFrame = frame(following, result)
        #expect(floatFrame.width == 30)
        #expect(followingFrame.minX - containerFrame.minX == 30)
    }

    @Test("clear applies to the selected side only")
    func directionalClearance() {
        let fixture = fixture([
            ("left", "float:left; width:20px; height:30px"),
            ("right", "float:right; width:20px; height:50px"),
            ("afterLeft", "clear:left; height:5px"),
            ("afterRight", "clear:right; height:5px"),
        ])
        let result = render(fixture)
        let container = frame(fixture.container, result)
        let afterLeft = frame(fixture.nodes["afterLeft"]!, result)
        let afterRight = frame(fixture.nodes["afterRight"]!, result)
        #expect(afterLeft.minY - container.minY == 30)
        #expect(afterRight.minY - container.minY == 50)
    }

    @Test("a block formatting context containing only floats has the float bottom as its content height")
    func floatContainment() {
        let fixture = fixture([
            ("left", "float:left; width:30px; height:35px"),
            ("right", "float:right; width:30px; height:20px"),
        ], containerStyle: "width:200px; overflow:hidden")
        let result = render(fixture)
        let container = frame(fixture.container, result)
        let left = frame(fixture.nodes["left"]!, result)
        #expect(container.height == left.height)
    }

    private func render(_ fixture: Fixture) -> LayoutResult {
        LayoutEngine.render(fixture.document, css: fixture.css, viewport: CGSize(width: 500, height: 200))
    }

    private func fixture(
        _ styles: [(String, String)],
        structure: [(String, [String])] = [],
        containerStyle: String = "width:200px"
    ) -> Fixture {
        let document = Node(tag: "#document")
        let body = Node(tag: "body")
        let container = Node(tag: "div", attributes: ["id": "container"])
        document.append(body)
        body.append(container)

        var nodes: [String: Node] = [:]
        for (name, _) in styles { nodes[name] = Node(tag: "div", attributes: ["id": name]) }
        let nested = Set(structure.flatMap(\.1))
        for (name, _) in styles where !nested.contains(name) && !structure.contains(where: { $0.0 == name }) {
            container.append(nodes[name]!)
        }
        for (parent, children) in structure {
            container.append(nodes[parent]!)
            for child in children { nodes[parent]!.append(nodes[child]!) }
        }
        let rules = ["#container { \(containerStyle) }"] + styles.map { "#\($0.0) { \($0.1) }" }
        return Fixture(document: document, container: container, nodes: nodes, css: rules.joined(separator: "\n"))
    }

    private func frame(_ node: Node, _ result: LayoutResult) -> CGRect {
        result.frames[ObjectIdentifier(node)]!
    }

    private struct Fixture {
        let document: Node
        let container: Node
        let nodes: [String: Node]
        let css: String
    }
}
