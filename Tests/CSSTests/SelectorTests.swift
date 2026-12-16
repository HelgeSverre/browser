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

    @Test func hostSelectorsAreValidButNeverMatchInDocumentScope() throws {
        let document = Node(tag: "#document")
        let root = Node(tag: "html", attributes: ["class": "active"])
        let child = Node(tag: "p")
        document.append(root)
        root.append(child)
        let sheet = StyleSheet(
            ":root, :host { --unit: 3px } p { margin-top: var(--unit) }",
            viewportWidth: 320
        )
        let style = sheet.style(for: child, inheriting: sheet.style(for: root))
        #expect(style["margin-top"] == "3px")
        let host = try #require(
            ElementSelector(validating: ":host, :host(html.active), :host-context(.active)")
        )
        #expect(!host.matches(root))
        #expect(ElementSelector(":host(.active), p").matches(child))
        for source in [":host()", ":host(p, q)", ":host(div p)", ":host(::before)", "p, :unknown"] {
            #expect(ElementSelector(validating: source) == nil, "\(source)")
        }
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

    @Test func relationalSelectorsMatchRelativeElementListsAndState() {
        let root = Node(tag: "main")
        let group = Node(tag: "section")
        let toggle = Node(tag: "button")
        let label = Node(tag: "label")
        let follow = Node(tag: "aside")
        let later = Node(tag: "aside")
        root.append(group)
        group.append(toggle)
        group.append(label)
        root.append(Node(tag: "#text", data: " "))
        root.append(follow)
        root.append(later)

        #expect(ElementSelector("section:has(> button + label)").matches(group))
        #expect(ElementSelector("main:has(> section button)").matches(root))
        #expect(ElementSelector("section:has(+ aside > button)").matches(group) == false)
        #expect(ElementSelector("section:has(button)").matches(group))
        #expect(!ElementSelector("section:has(:scope > button)").matches(group))
        #expect(ElementSelector("section:has(+ aside)").matches(group))
        #expect(ElementSelector("section:has(~ aside)").matches(group))
        #expect(!ElementSelector("section:has(> aside)").matches(group))

        let siblingButton = Node(tag: "button")
        follow.append(siblingButton)
        #expect(ElementSelector("section:has(+ aside > button)").matches(group))
        #expect(ElementSelector("section:has(+ aside > :is(button, select))").matches(group))
        #expect(!ElementSelector("section:has(+ aside > :not(button))").matches(group))
        #expect(ElementSelector("section:has(+ aside + aside)").matches(group))

        let sheet = StyleSheet(
            "section:has(> :hover), section:has(:focus-visible) { color: red }",
            viewportWidth: 100
        )
        #expect(sheet.style(for: group)["color"] == nil)
        toggle.userActionState = [.hover]
        #expect(sheet.style(for: group)["color"] == "red")
        toggle.userActionState = [.focusVisible]
        #expect(sheet.style(for: group)["color"] == "red")

        let precedence = StyleSheet(
            "section:has(.hot){color:red} section{color:blue}",
            viewportWidth: 100
        )
        toggle.setAttribute("class", value: "hot")
        #expect(precedence.style(for: group)["color"] == "red")

        for source in [
            "section:has()", "section:has(:has(button))", "section:has(::before)", "section:has(, button)",
            "section:has(button,)",
        ] {
            #expect(ElementSelector(validating: source) == nil)
        }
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

    @Test func universalSelectorDoesNotMatchTheDocumentAncestor() {
        let document = Node(tag: "#document")
        let root = Node(tag: "html")
        document.append(root)

        #expect(!ElementSelector("* > html").matches(root))
    }

    @Test func attributesAndMalformedInput() {
        let node = Node(tag: "a", attributes: ["href": "/path/page.HTML", "rel": "preload stylesheet"])
        for source in [
            "a[href^='/path']", "[rel~=stylesheet]", "a[href$='.html' i]", "a[href*='page']", "a:any-link",
        ] {
            #expect(ElementSelector(source).matches(node))
        }
        for source in [
            "a[]", "[=]", "a::after", "a[rel=]", "a[rel='unclosed]", "a:made-up", "a:hover", "a:not(", "a >",
        ] {
            #expect(!ElementSelector(source).matches(node))
        }
    }

    @Test func unclosedBlocksAndNamespaceWildcardsFollowSelectorGrammar() {
        let document = Node(tag: "#document")
        let html = Node(tag: "html")
        let first = Node(tag: "div", attributes: ["data-role": "lead"])
        let second = Node(tag: "span")
        document.append(html)
        html.append(first)
        html.append(second)

        #expect(ElementSelector(validating: "[data-role") != nil)
        #expect(ElementSelector("[data-role").matches(first))
        #expect(ElementSelector(validating: ":nth-child(1") != nil)
        #expect(ElementSelector(":nth-child(1").matches(first))
        #expect(ElementSelector("*|div").matches(first))
        #expect(ElementSelector("*|*").matches(second))
        #expect(ElementSelector("|div").matches(first) == false)

        #expect(ElementSelector(validating: "#token\\") != nil)
        for source in ["#123", "[data-role='unclosed]", "prefix|div", "*|"] {
            #expect(ElementSelector(validating: source) == nil, "\(source)")
        }
    }

    @Test func functionalListsMatchAndCarryAppropriateSpecificity() {
        let node = Node(tag: "span", attributes: ["class": "hot"])
        let sheet = StyleSheet(
            "span.hot{color:red} :is(#id,span){color:green} :where(#id,.hot){color:blue}",
            viewportWidth: 800
        )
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
        let sheet = StyleSheet(
            "a { color: black } a::before { color:red; content:'x' } a:after { color:blue; content:'y' }",
            viewportWidth: 800
        )
        #expect(sheet.style(for: node)["color"] == "black")
        #expect(
            sheet.style(for: sheet.match(node, pseudoElement: "before"), inheriting: [:])["color"] == "red"
        )
        #expect(
            sheet.style(for: sheet.match(node, pseudoElement: "after"), inheriting: [:])["color"] == "blue"
        )
        #expect(!ElementSelector("a::before").matches(node))
        #expect(ElementSelector(validating: "a::before.extra") == nil)
    }
}
