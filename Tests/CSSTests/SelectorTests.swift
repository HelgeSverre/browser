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

    @Test func userActionsMatchOnTheAppropriateElement() {
        let group = Node(tag: "section")
        let button = Node(tag: "button")
        group.append(button)
        let selector = ElementSelector("section:focus-within:hover > :is(:active, :focus-visible):focus")
        #expect(!selector.matches(button))
        group.userActionState = [.focusWithin, .hover]
        button.userActionState = [.focus, .active]
        #expect(selector.matches(button))
        #expect(!ElementSelector(":focus-visible").matches(button))
        button.userActionState = [.focus, .focusVisible]
        #expect(selector.matches(button))
        #expect(!ElementSelector(":focus").matches(group))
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

    @Test func functionalListsMatchAndCarryAppropriateSpecificity() {
        let node = Node(tag: "span", attributes: ["class": "hot"])
        let sheet = StyleSheet("span.hot{color:red} :is(#id,span){color:green} :where(#id,.hot){color:blue}",viewportWidth: 800)
        #expect(sheet.style(for: node)["color"] == "green")
        #expect(ElementSelector(":is([=], .hot)").matches(node))
        #expect(ElementSelector(":where([=], .hot)").matches(node))
        #expect(!ElementSelector(":not([=], .cold)").matches(node))
        #expect(!ElementSelector(":not(:made-up)").matches(node))
        #expect(!ElementSelector(":not(.cold,)").matches(node))
        #expect(!ElementSelector(":not(:nth-child(bogus))").matches(node))
        #expect(ElementSelector(":not(:hover)").matches(node))
        #expect(!ElementSelector("span, [=]").matches(node))

        let malformedList = StyleSheet("span, [=] { color: red }", viewportWidth: 800)
        let resetList = StyleSheet("span, :before, ::after { color: green }", viewportWidth: 800)
        #expect(malformedList.style(for: node)["color"] == nil)
        #expect(resetList.style(for: node)["color"] == "green")
    }

    @Test func pseudoElementsMatchTheOriginatingElementOnlyInTheirOwnCascade() {
        let node = Node(tag: "a")
        let sheet = StyleSheet("a { color: black } a::before { color:red; content:'x' } a:after { color:blue; content:'y' }", viewportWidth: 800)
        #expect(sheet.style(for: node)["color"] == "black")
        #expect(sheet.style(for: sheet.match(node, pseudoElement: "before"), inheriting: [:])["color"] == "red")
        #expect(sheet.style(for: sheet.match(node, pseudoElement: "after"), inheriting: [:])["color"] == "blue")
        #expect(!ElementSelector("a::before").matches(node))
        #expect(ElementSelector(validating: "a::before.extra") == nil)
    }
}
