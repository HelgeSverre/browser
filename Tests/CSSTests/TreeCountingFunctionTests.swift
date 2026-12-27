import CoreGraphics
import DOM
import Testing

@testable import CSS

@Suite("CSS Values 5 sibling-index() and sibling-count()")
struct TreeCountingFunctionTests {
    private struct SiblingFixture {
        let parent: Node
        let children: [Node]
    }

    private func makeSiblings(parentTag: String = "div", childTag: String, count: Int) -> SiblingFixture {
        let parent = Node(tag: parentTag)
        var children: [Node] = []
        for _ in 0..<count {
            let child = Node(tag: childTag)
            parent.append(child)
            children.append(child)
        }
        return SiblingFixture(parent: parent, children: children)
    }

    @Test func evaluatesStandaloneOnElementSiblingsIgnoringNonElements() {
        let list = Node(tag: "ul")
        list.append(Node(tag: "#text", data: "text"))
        list.append(Node(tag: "#comment", data: "comment"))
        let first = Node(tag: "li")
        let second = Node(tag: "li")
        let third = Node(tag: "li")
        list.append(first)
        list.append(Node(tag: "#text", data: " more "))
        list.append(second)
        list.append(third)
        list.append(Node(tag: "#comment", data: "end"))
        let items = [first, second, third]

        let sheet = StyleSheet(
            "li { z-index: sibling-index(); order: sibling-count(); column-count: SIBLING-COUNT( /* c */ ); }",
            viewportWidth: 800
        )
        let styles = items.map { sheet.style(for: $0) }
        #expect(styles.map { $0["z-index"] } == ["1", "2", "3"])
        #expect(styles.map { $0["order"] } == ["3", "3", "3"])
        #expect(styles.map { $0["column-count"] } == ["3", "3", "3"])

        // Siblings matching identical rules must not share cached styles when tree-counting is used.
        #expect(!sheet.match(items[0]).matchesSameRules(as: sheet.match(items[1])))
        _ = list
    }

    @Test func evaluatesRootAndDetachedElementsAsOne() {
        let doc = Node(tag: "#document")
        doc.append(Node(tag: "#comment", data: "leading"))
        let html = Node(tag: "html")
        doc.append(html)
        let detached = Node(tag: "div")

        let sheet = StyleSheet(
            "html, div { z-index: sibling-index(); order: sibling-count(); }",
            viewportWidth: 800
        )
        let rootStyle = sheet.style(for: html)
        #expect(rootStyle["z-index"] == "1")
        #expect(rootStyle["order"] == "1")

        let detachedStyle = sheet.style(for: detached)
        #expect(detachedStyle["z-index"] == "1")
        #expect(detachedStyle["order"] == "1")
        _ = doc
    }

    @Test func pseudoElementsUseOriginatingElement() {
        let fixture = makeSiblings(childTag: "span", count: 4)
        let spans = fixture.children

        let sheet = StyleSheet(
            "span::before { content: ''; z-index: sibling-index(); order: sibling-count(); }",
            viewportWidth: 800
        )
        let secondBefore = sheet.style(
            for: sheet.match(spans[1], pseudoElement: "before"),
            inheriting: [:]
        )
        #expect(secondBefore["z-index"] == "2")
        #expect(secondBefore["order"] == "4")

        let fourthBefore = sheet.style(
            for: sheet.match(spans[3], pseudoElement: "before"),
            inheriting: [:]
        )
        #expect(fourthBefore["z-index"] == "4")
        #expect(fourthBefore["order"] == "4")
        _ = fixture.parent
    }

    @Test func evaluatesInsideMathFunctionsAndLengths() throws {
        let fixture = makeSiblings(parentTag: "section", childTag: "p", count: 5)
        let paragraphs = fixture.children

        let sheet = StyleSheet(
            """
            p {
                opacity: calc(sibling-index() / sibling-count());
                z-index: min(sibling-index(), 3);
                order: max(sibling-index(), 2);
                column-count: clamp(2, sibling-index(), 4);
                flex-grow: round(up, sibling-index(), 2);
                flex-shrink: mod(sibling-index(), 2);
                tab-size: rem(sibling-index(), 3);
                width: calc(sibling-index() * 10px);
                height: calc(100% / sibling-count());
                rotate: calc(sibling-index() * 30deg);
                animation-delay: calc((sibling-index() - 1) * 100ms);
                grid-template-columns: repeat(sibling-count(), 1fr);
            }
            """,
            viewportWidth: 800
        )

        let third = sheet.style(for: paragraphs[2])
        #expect(third["opacity"] == "0.6")
        #expect(third["z-index"] == "3")
        #expect(third["order"] == "3")
        #expect(third["column-count"] == "3")
        #expect(third["flex-grow"] == "4")
        #expect(third["flex-shrink"] == "1")
        #expect(third["tab-size"] == "0")
        #expect(third["rotate"] == "90deg")
        #expect(third["animation-delay"] == "0.2s")
        #expect(third["grid-template-columns"] == "repeat(5, 1fr)")

        let lengths = CSSLength(fontSize: 16, viewport: CGSize(width: 800, height: 600))
        #expect(lengths.resolve(try #require(third["width"]), basis: 200) == 30)
        #expect(lengths.resolve(try #require(third["height"]), basis: 200) == 40)

        let fifth = sheet.style(for: paragraphs[4])
        #expect(fifth["z-index"] == "3")
        #expect(fifth["column-count"] == "4")
        #expect(fifth["tab-size"] == "2")
        #expect(lengths.resolve(try #require(fifth["width"]), basis: 200) == 50)
        _ = fixture.parent
    }

    @Test func evaluatesInsideColorFunctions() throws {
        let fixture = makeSiblings(childTag: "i", count: 4)
        let items = fixture.children

        let sheet = StyleSheet(
            """
            i {
                color: rgb(calc(sibling-index() * 50) 0 0);
                background-color: hsl(calc(sibling-index() * 60deg) 100% 50%);
                border-top-color: rgb(from rgb(10 20 30) calc(r * sibling-index()) g b);
                outline-color: rgb(sibling-index() sibling-count() 0);
            }
            """,
            viewportWidth: 800
        )

        let third = sheet.style(for: items[2])
        let fgText = try #require(third["color"])
        let fg = try #require(parseColor(fgText))
        #expect(abs(fg.x - Float(150.0 / 255.0)) < 1e-3)
        #expect(abs(fg.y) < 1e-3)
        #expect(abs(fg.z) < 1e-3)

        // 3 * 60deg = 180deg -> cyan (0, 1, 1)
        let bgText = try #require(third["background-color"])
        let bg = try #require(parseColor(bgText))
        #expect(abs(bg.x) < 1e-3)
        #expect(abs(bg.y - 1.0) < 1e-3)
        #expect(abs(bg.z - 1.0) < 1e-3)

        // Relative color: r=10 * 3 = 30
        let borderText = try #require(third["border-top-color"])
        let border = try #require(parseColor(borderText))
        #expect(abs(border.x - Float(30.0 / 255.0)) < 1e-3)
        #expect(abs(border.y - Float(20.0 / 255.0)) < 1e-3)
        #expect(abs(border.z - Float(30.0 / 255.0)) < 1e-3)

        // Standalone rgb(3 4 0)
        let outlineText = try #require(third["outline-color"])
        let outline = try #require(parseColor(outlineText))
        #expect(abs(outline.x - Float(3.0 / 255.0)) < 1e-3)
        #expect(abs(outline.y - Float(4.0 / 255.0)) < 1e-3)
        _ = fixture.parent
    }

    @Test func worksWithCustomPropertiesAndPreservesStrings() {
        let fixture = makeSiblings(childTag: "a", count: 2)
        let links = fixture.children

        let sheet = StyleSheet(
            """
            a {
                --idx: sibling-index();
                z-index: calc(var(--idx) * 10);
                content: "sibling-index()";
            }
            """,
            viewportWidth: 800
        )
        let first = sheet.style(for: links[0])
        let second = sheet.style(for: links[1])
        #expect(first["z-index"] == "10")
        #expect(second["z-index"] == "20")
        #expect(first["content"] == "\"sibling-index()\"")
        _ = fixture.parent
    }

    @Test func supportsAndAtSupportsValidation() {
        #expect(StyleSheet.supports("z-index: sibling-index()"))
        #expect(StyleSheet.supports("z-index: sibling-count()"))
        #expect(StyleSheet.supports("order: calc(sibling-count() - sibling-index())"))
        #expect(StyleSheet.supports("width: calc(sibling-index() * 10px)"))
        #expect(StyleSheet.supports("opacity: calc(sibling-index() / sibling-count())"))
        #expect(StyleSheet.supports("z-index: clamp(1, sibling-index(), 5)"))
        #expect(StyleSheet.supports("z-index: mod(sibling-index(), 2)"))
        #expect(StyleSheet.supports("z-index: rem(sibling-index(), 2)"))
        #expect(StyleSheet.supports("color: rgb(calc(sibling-index() * 50) 0 0)"))
        #expect(StyleSheet.supports("color: rgb(sibling-index() 0 0)"))
        #expect(StyleSheet.supports("grid-column-start: calc(sibling-index() - 1)"))

        // Reject arguments, bare identifiers, and mismatched types
        #expect(!StyleSheet.supports("z-index: sibling-index(1)"))
        #expect(!StyleSheet.supports("z-index: sibling-count(2)"))
        #expect(!StyleSheet.supports("z-index: sibling-index(,)"))
        #expect(!StyleSheet.supports("z-index: sibling-index"))
        #expect(!StyleSheet.supports("width: sibling-index()"))
        #expect(!StyleSheet.supports("border-width: sibling-count()"))
        #expect(!StyleSheet.supports("color: rgb(sibling-index(1) 0 0)"))

        let fixture = makeSiblings(childTag: "span", count: 2)
        let spans = fixture.children
        let sheet = StyleSheet(
            """
            @supports (z-index: sibling-index()) {
                span { z-index: sibling-index(); }
            }
            @supports (z-index: sibling-index(1)) {
                span { order: 99; }
            }
            """,
            viewportWidth: 800
        )
        #expect(sheet.style(for: spans[1])["z-index"] == "2")
        #expect(sheet.style(for: spans[1])["order"] == nil)
        _ = fixture.parent
    }
}
