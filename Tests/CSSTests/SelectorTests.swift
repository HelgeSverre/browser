import CSS
import DOM
import Testing

@Suite struct SelectorTests {
    @Test func selectorRelationships() {
        let root = Node(tag: "div")
        let span = Node(tag: "span")
        let title = Node(tag: "h1")
        let target = Node(tag: "p", attributes: ["class": "lead sm:wide"])
        root.append(span)
        root.append(title)
        root.append(Node(tag: "#text", data: " "))
        root.append(target)
        #expect(ElementSelector("span ~ p").matches(target))
        #expect(!ElementSelector("span + p").matches(target))
        #expect(ElementSelector("div > h1 + p.sm\\:wide").matches(target))
        #expect(ElementSelector("div > h1 + p:last-child").matches(target))
        #expect(ElementSelector("div p:nth-child(2n + 1)").matches(target))
        #expect(ElementSelector("p:nth-last-of-type(1)").matches(target))
        #expect(!ElementSelector("p:nth-child(-n+2)").matches(target))
        #expect(ElementSelector(":is(a, :where(p.lead)):not(.disabled, .hidden)").matches(target))
        #expect(!ElementSelector(":not(span, p)").matches(target))
    }

    @Test func chainedDescendantAfterChild() {
        let a = Node(tag: "article")
        let b = Node(tag: "div")
        let c = Node(tag: "span")
        let d = Node(tag: "b")
        a.append(b)
        b.append(c)
        c.append(d)
        #expect(ElementSelector("article > div b").matches(d))
        #expect(!ElementSelector("article > span b").matches(d))
    }

    @Test func attributesAndMalformedInput() {
        let node = Node(tag: "a", attributes: ["href": "/path/page.HTML", "rel": "preload stylesheet"])
        for source in ["a[href^='/path']", "[rel~=stylesheet]", "a[href$='.html' i]", "a[href*='page']", "a:any-link"] {
            #expect(ElementSelector(source).matches(node))
        }
        for source in ["a[]", "[=]", "a::after", "a[rel=]", "a[rel='unclosed]", "a:made-up", "a:hover", "a:not(", "a >"] {
            #expect(!ElementSelector(source).matches(node))
        }
    }

    @Test func functionalSpecificity() {
        let node = Node(tag: "span", attributes: ["class": "hot"])
        let sheet = StyleSheet("span.hot{color:red} :is(#id,span){color:green} :where(#id,.hot){color:blue}",viewportWidth: 800)
        #expect(sheet.style(for: node)["color"] == "green")
    }
}
