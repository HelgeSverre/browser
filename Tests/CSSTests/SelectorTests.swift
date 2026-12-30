import DOM
import Testing

@testable import CSS

@Suite struct SelectorTests {
    @Test func nestedSelectorsReuseParentsAndNormalizeImplicitDescendants() throws {
        let document = Node(tag: "#document")
        let wrapper = Node(tag: "div", attributes: ["class": "wrapper"])
        let section = Node(tag: "section", attributes: ["id": "primary", "class": "active"])
        let direct = Node(tag: "p", attributes: ["class": "item"])
        let nestedWrapper = Node(tag: "div")
        let indirect = Node(tag: "p", attributes: ["class": "item"])
        document.append(wrapper)
        wrapper.append(section)
        section.append(direct)
        section.append(nestedWrapper)
        nestedWrapper.append(indirect)
        let firstTarget = Node(tag: "article", attributes: ["class": "target"])
        let separator = Node(tag: "div", attributes: ["class": "step"])
        let lastTarget = Node(tag: "article", attributes: ["class": "target"])
        document.append(firstTarget)
        document.append(separator)
        document.append(lastTarget)

        let parents = Selector.list(".notice, #primary")
        let descendant = try #require(Selector.nestedList(".item", parents: parents).first)
        let child = try #require(Selector.nestedList("> .item", parents: parents).first)
        let sameElement = try #require(Selector.nestedList("&.active", parents: parents).first)
        let repeatedParent = try #require(Selector.nestedList("&&", parents: parents).first)
        let ancestorBeforeParent = try #require(Selector.nestedList(".wrapper &", parents: parents).first)
        let generated = try #require(Selector.nestedList("&::before", parents: parents).first)
        let relativeWithParent = try #require(
            Selector.nestedList("+ .step + &", parents: Selector.list(".target")).first
        )

        let interactive = try #require(
            Selector.nestedList(".item", parents: Selector.list(".notice:hover")).first
        )
        #expect(interactive.userActions.contains(.hover))
        #expect(descendant.matches(direct))
        #expect(descendant.matches(indirect))
        #expect(child.matches(direct))
        #expect(!child.matches(indirect))
        #expect(sameElement.matches(section))
        #expect(repeatedParent.matches(section))
        #expect(ancestorBeforeParent.matches(section))
        #expect(relativeWithParent.matches(lastTarget))
        #expect(generated.pseudoElement == "before")
        #expect(sameElement.specificity == 10_100)
        #expect(repeatedParent.specificity == 20_000)

        // CSS Nesting §2.1: top-level `&` matches the scoping root (`:scope` / document root) with specificity 0.
        let topLevelAmp = try #require(Selector.list("&").first)
        #expect(topLevelAmp.specificity == 0)
        #expect(topLevelAmp.matches(wrapper))
        #expect(!topLevelAmp.matches(section))
        #expect(topLevelAmp.matches(section, scope: section))
        #expect(!topLevelAmp.matches(wrapper, scope: section))
        #expect(ElementSelector.serialized("&") == "&")

        let topLevelActive = try #require(Selector.list("&.active").first)
        #expect(topLevelActive.specificity == 100)
        #expect(!topLevelActive.matches(wrapper))
        #expect(!topLevelActive.matches(section))
        #expect(topLevelActive.matches(section, scope: section))

        // Nested `&` under a pseudo-element matches nothing while preserving specificity.
        let pseudoOnly = try #require(Selector.nestedList("&", parents: Selector.list("p::before")).first)
        #expect(pseudoOnly.specificity == 2)
        #expect(!pseudoOnly.matches(direct))
        #expect(!pseudoOnly.matches(wrapper))
        let pseudoChild = try #require(
            Selector.nestedList("& span", parents: Selector.list("p::before")).first
        )
        #expect(!pseudoChild.matches(Node(tag: "span")))

        // Mixed parent lists still match non-pseudo-element selectors and keep max specificity.
        let mixed = try #require(
            Selector.nestedList("&", parents: Selector.list("p::before, section")).first
        )
        #expect(mixed.specificity == 2)
        #expect(!mixed.matches(direct))
        #expect(mixed.matches(section))

        #expect(Selector.nestedList("& >", parents: parents).isEmpty)
        #expect(Selector.nestedList("&, , .item", parents: parents).isEmpty)
        #expect(Selector.nestedList("&", parents: []).isEmpty)
        #expect(
            ElementSelector.serializedNested(".item, > .item, &.active")
                == "& .item, & > .item, &.active"
        )
        #expect(ElementSelector.serializedNested(".wrapper &") == ".wrapper &")
        #expect(ElementSelector.serializedNested("+ .step + &") == "& + .step + &")
        #expect(ElementSelector.serializedNested("& >") == nil)
        #expect(ElementSelector.serializedNested("&, , .item") == nil)
    }

    @Test func selectorsSearchTheEntireSiblingList() {
        let root = Node(tag: "div")
        root.append(Node(tag: "b"))
        for _ in 0..<8_200 { root.append(Node(tag: "i")) }
        let last = Node(tag: "p")
        root.append(last)
        #expect(Selector("b ~ p").matches(last))
        #expect(Selector("div:has(> p)").matches(root))
        #expect(Selector(String(repeating: "i + ", count: 70) + "p").matches(last))
        #expect(
            Selector(String(repeating: ":is(", count: 16) + "p" + String(repeating: ")", count: 16)).matches(
                last
            )
        )
        #expect(Selector("div" + String(repeating: " ", count: 33_000) + "> p").matches(last))
    }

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

    @Test func classIndexAndTokenSelectorsSplitOnlyAtASCIIWhitespace() {
        let node = Node(tag: "p", attributes: ["class": "first\u{a0}last\tother"])
        let selector = #".first\a0 last.other"#
        let sheet = StyleSheet("\(selector) {color: red} .first {color: blue}", viewportWidth: 800)
        #expect(ElementSelector(selector).matches(node))
        #expect(ElementSelector("[class~='first\u{a0}last']").matches(node))
        #expect(sheet.style(for: node)["color"] == "red")

        node.setAttribute("class", value: "first\u{c}last other")
        #expect(!ElementSelector(selector).matches(node))
        #expect(sheet.style(for: node)["color"] == "blue")
    }

    @Test func ancestorClassSelectorsReadLiveTokens() {
        let parent = Node(tag: "div", attributes: ["class": "  first\r\ncafe\u{301}\tfirst "])
        let child = Node(tag: "p")
        parent.append(child)
        let classes = ElementSelector(".café.first.café p")
        let word = ElementSelector("[class~='café'] p")
        #expect(classes.matches(child))
        #expect(word.matches(child))
        #expect(!ElementSelector("[class~=''] p").matches(child))

        parent.setAttribute("class", value: "first caféine")
        #expect(!classes.matches(child))
        #expect(!word.matches(child))
    }

    /// Selectors 4 §16. Each combinator reaches the ancestor or sibling that the rule names.
    @Test(arguments: [
        (".outer #middle > p a", true), ("SECTION a", true), ("p.missing a", false), ("#outer a", false),
        ("i + a", true), (".outer i ~ a", true), (".missing i + a", false), ("i.outer + a", false),
        (".café a", true), (".cafés a", false), ("foreignObject a", true), ("foreignobject a", false),
        (":is(.outer) a", true), (":is(.missing) a", false), (":is(.missing, section) a", true),
        (":not(.missing) a", true), (":is(.outer p) a", true), (":is(.missing p) a", false),
        (":has(> i) a", true), ("[class~=outer] a", true), ("a a", false), ("a", true),
    ])
    func rulesFindTheirAncestors(selector: String, matches: Bool) throws {
        let document = Node(tag: "#document")
        let section = Node(tag: "section", attributes: ["class": "first\u{c}outer cafe\u{301}"])
        let foreign = Node(tag: "foreignObject", namespace: .svg)
        let middle = Node(tag: "div", attributes: ["id": "middle"])
        let paragraph = Node(tag: "p")
        let link = Node(tag: "a")
        document.append(section)
        section.append(foreign)
        foreign.append(middle)
        middle.append(paragraph)
        paragraph.append(Node(tag: "i"))
        paragraph.append(link)
        let sheet = StyleSheet("\(selector) { color: red }", viewportWidth: 800)
        #expect(sheet.style(for: link)["color"] == (matches ? "red" : nil))
        #expect(try #require(ElementSelector(validating: selector)).matches(link) == matches)
    }

    /// The bound is far from both sides: walking the ancestors for each rule takes over 60 times longer.
    @Test func rulesWithMissingAncestorsCostTheSameAtAnyDepth() {
        func link(depth: Int) -> (root: Node, link: Node) {
            let root = Node(tag: "div")
            var parent = root
            for _ in 1..<depth {
                let child = Node(tag: "div")
                parent.append(child)
                parent = child
            }
            let link = Node(tag: "a")
            parent.append(link)
            return (root, link)
        }
        let css = (0..<2000).map { ".missing-\($0) a { color: red }" }.joined()
        let sheet = StyleSheet(css, viewportWidth: 800)
        func cost(depth: Int, _ work: (Node, Node) -> Void) -> Duration {
            let tree = link(depth: depth)
            return (0..<3).map { _ in ContinuousClock().measure { work(tree.root, tree.link) } }.min()!
        }
        func match(_ root: Node, _ link: Node) { _ = sheet.match(link) }
        #expect(cost(depth: 400, match) < cost(depth: 4, match) * 20)

        let hover = StyleSheet(css.replacing(" a {", with: " a:hover {"), viewportWidth: 800)
        func index(_ root: Node, _ link: Node) { _ = hover.userActionMatcher(in: root) }
        #expect(cost(depth: 400, index) < cost(depth: 4, index) * 20)
    }

    @Test func hostSelectorsMatchOnlyFromTheirOwnShadowTree() throws {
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

        let element = Node(tag: "div", attributes: ["class": "active"])
        root.append(element)
        let shadow = try #require(element.attachShadow(.init(mode: .closed)))
        let label = Node(tag: "p")
        shadow.append(label)
        let component = StyleSheet(
            """
            :host(.active) { color: red }
            :host { color: green }
            :host(:hover) > p { width: 12px }
            :host(.active) p { height: 18px }
            :is(:host, aside):has(> p) { border-top-width: 5px }
            div, :host.active, html :host, *, *:host, :not(.missing) { color: blue !important }
            div > p, html p { margin-top: 8px }
            """,
            viewportWidth: 320
        )
        let scoped = sheet.withShadowSheets([ObjectIdentifier(shadow): component])
        #expect(!host.matches(element))
        #expect(scoped.style(for: element)["color"] == "red")
        #expect(scoped.style(for: element)["border-top-width"] == "5px")
        #expect(scoped.style(for: label)["height"] == "18px")
        #expect(scoped.style(for: label)["margin-top"] == nil)
        var actions = scoped.userActionMatcher(in: document)
        element.userActionState = .hover
        #expect(actions.changedElements(for: .hover).contains { $0 === label })
        #expect(scoped.style(for: label)["width"] == "12px")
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

        // :link / :any-link match HTML a/area[href] and SVG a[href | xlink:href], not SVG area or XML a.
        let svgXLink = Node(tag: "a", namespace: .svg)
        svgXLink.updateAttribute(
            QualifiedName("href", namespace: QualifiedName.xlink, prefix: "xlink"),
            value: "/svg-target"
        )
        let svgHref = Node(tag: "a", namespace: .svg, attributes: ["href": "/svg-direct"])
        let svgBare = Node(tag: "a", namespace: .svg)
        let svgArea = Node(tag: "area", namespace: .svg, attributes: ["href": "/ignored"])
        let htmlArea = Node(tag: "area", namespace: .html, attributes: ["href": "/region"])
        let htmlXLinkOnly = Node(tag: "a", namespace: .html)
        htmlXLinkOnly.updateAttribute(
            QualifiedName("href", namespace: QualifiedName.xlink, prefix: "xlink"),
            value: "/ignored"
        )
        let xmlLink = Node(tag: "a", namespace: .other("urn:custom"), attributes: ["href": "/xml"])
        for pseudo in [":link", ":any-link"] {
            let selector = ElementSelector(pseudo)
            #expect(selector.matches(node))
            #expect(selector.matches(htmlArea))
            #expect(selector.matches(svgXLink))
            #expect(selector.matches(svgHref))
            #expect(!selector.matches(svgBare))
            #expect(!selector.matches(svgArea))
            #expect(!selector.matches(htmlXLinkOnly))
            #expect(!selector.matches(xmlLink))
        }

        // HTML §4.16.2 ASCII case-insensitive attribute values in HTML documents.
        let htmlDoc = Node(tag: "#document")
        let input = Node(
            tag: "input",
            attributes: [
                "type": "radio", "dir": "rtl", "method": "post", "scope": "col",
                "enctype": "multipart/form-data", "lang": "en-US", "media": "screen",
                "value": "Radio", "data-key": "k",
            ]
        )
        let form = Node(tag: "form", attributes: ["method": "post"])
        htmlDoc.append(input)
        htmlDoc.append(form)
        for source in [
            #"[type="RADIO"]"#, #"[type^="RAD"]"#, #"[dir="RTL"]"#, #"[method="POST"]"#,
            #"[scope="COL"]"#, #"[enctype*="FORM-DATA"]"#, #"[lang|="EN"]"#, #"[media="SCREEN"]"#,
            #"[type="radio" s]"#, #"[value="radio" i]"#, #"[rel~="STYLESHEET"]"#,
        ] {
            let target = source.contains("rel") ? node : input
            #expect(ElementSelector(source).matches(target), "\(source)")
        }
        for source in [
            #"[type="RADIO" s]"#, #"[value="RADIO"]"#, #"[data-key="K"]"#,
        ] {
            #expect(!ElementSelector(source).matches(input), "\(source)")
        }
        #expect(ElementSelector(#"[method="POST"]"#).matches(form))

        // ASCII-only folding must not fold Kelvin sign U+212A to ASCII 'k'.
        let kelvin = Node(tag: "div", attributes: ["data-key": "\u{212A}", "type": "\u{212A}"])
        htmlDoc.append(kelvin)
        #expect(!ElementSelector(#"[data-key="k" i]"#).matches(kelvin))
        #expect(!ElementSelector(#"[type="k"]"#).matches(kelvin))

        // XML documents and SVG elements remain case-sensitive unless `i` is specified.
        let xmlDoc = Node.emptyDocument()
        let xmlInput = Node(tag: "input", namespace: .html, attributes: ["type": "radio"])
        xmlDoc.append(xmlInput)
        #expect(!ElementSelector(#"[type="RADIO"]"#).matches(xmlInput))
        #expect(ElementSelector(#"[type="RADIO" i]"#).matches(xmlInput))
        #expect(ElementSelector(#"[type="radio"]"#).matches(xmlInput))

        let svgNode = Node(tag: "rect", namespace: .svg, attributes: ["type": "radio"])
        htmlDoc.append(svgNode)
        #expect(!ElementSelector(#"[type="RADIO"]"#).matches(svgNode))
        #expect(ElementSelector(#"[type="RADIO" i]"#).matches(svgNode))
    }

    @Test func quotedAttributeSelectorsDecodeCSSIdentifierEscapes() {
        let cases = [
            ("123", #"[value="\31 23"]"#),
            ("-1abc", #"[value="-\31 abc"]"#),
            ("two words", #"[value="two\ words"]"#),
            ("a.b", #"[value="a\2e b"]"#),
            ("a\"b", #"[value="a\"b"]"#),
            ("a\\b", #"[value="a\\b"]"#),
            ("\u{FFFD}", #"[value="\0"]"#),
        ]
        for (value, selector) in cases {
            #expect(
                ElementSelector(selector).matches(Node(tag: "option", attributes: ["value": value])),
                "value: \(value), selector: \(selector)"
            )
        }

        let continued = "[value=\"a\\" + "\n" + "b\"]"
        #expect(ElementSelector(continued).matches(Node(tag: "option", attributes: ["value": "ab"])))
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

    @Test func nthSyntaxRetainsTokenBoundariesAndSerializesCanonically() {
        let document = Node(tag: "#document")
        let root = Node(tag: "div")
        document.append(root)
        let first = Node(tag: "i")
        let second = Node(tag: "i")
        let third = Node(tag: "i")
        root.append(first)
        root.append(second)
        root.append(third)

        #expect(
            ElementSelector.serialized(#"p:nth-child(odd)+[title=":nth-child(odd)"],a>b"#)
                == #"p:nth-child(2n+1) + [title=":nth-child(odd)"], a > b"#
        )
        #expect(ElementSelector.serialized(":nth-child(+n - 1)") == ":nth-child(n-1)")
        #expect(ElementSelector.serialized(":nth-child(-1n + 0)") == ":nth-child(-n)")
        #expect(ElementSelector.serialized(":nth-child(0n + 2)") == ":nth-child(2)")
        #expect(ElementSelector.serialized(":nth-child(+ n)") == nil)
        #expect(ElementSelector.serialized(":nth-child(2 n + 1)") == nil)

        #expect(ElementSelector(":nth-child(2n + 1)").matches(first))
        #expect(!ElementSelector(":nth-child(2n + 1)").matches(second))
        #expect(ElementSelector(":nth-child(2n + 1)").matches(third))
    }

    @Test func filteredNthCountsOnlyMatchingSiblings() throws {
        let document = Node(tag: "#document")
        let list = Node(tag: "ul")
        document.append(list)
        for name in ["a", "b", "a", "a", "b"] {
            list.append(Node(tag: "li", attributes: ["class": name]))
        }
        func matches(_ source: String) throws -> [Int] {
            let selector = try #require(ElementSelector(validating: source))
            return list.children.indices.filter { selector.matches(list.children[$0]) }
        }
        #expect(try matches(":nth-child(odd of .a)") == [0, 3])
        #expect(try matches(":nth-last-child(1 OF .a)") == [3])
        #expect(try matches(":nth-child(n+2 of .a, ul > .b)") == [1, 2, 3, 4])
        #expect(try matches(".a:not(:nth-child(1 of .a))") == [2, 3])
        #expect(try matches(":nth-child(1 of :nth-child(even of .a))") == [2])

        list.children[0].setAttribute("class", value: "b")
        #expect(try matches(":nth-child(odd of .a)") == [2])
        list.append(list.children[2])
        #expect(try matches(":nth-child(odd of .a)") == [2])
        #expect(try matches(":nth-last-child(1 of .a)") == [4])

        let sheet = StyleSheet(
            ":nth-child(n of li, .b) { color: red } li.b { color: blue } li:first-child { color: green }",
            viewportWidth: 100
        )
        #expect(sheet.style(for: list.children[0])["color"] == "red")
        for (source, expected) in [
            (":nth-child(odd of .a)", ":nth-child(2n+1 of .a)"),
            (":nth-last-child(+3 of  *,b>i )", ":nth-last-child(3 of *, b > i)"),
            (":nth-child(n of.a)", ":nth-child(n of .a)"),
        ] {
            #expect(ElementSelector.serialized(source) == expected)
        }
        for source in ["2 of", "2 of ,", "2of .a", "of .a", "2 of .a, :unknown", "2 of ::before"] {
            #expect(ElementSelector(validating: ":nth-child(\(source))") == nil, "\(source)")
        }
        #expect(ElementSelector(validating: ":nth-of-type(2 of .a)") == nil)
    }

    @Test func webkitNamesKeepTheirSelectorListValid() {
        let field = Node(tag: "input", attributes: ["href": ""])
        let link = Node(tag: "a", attributes: ["href": "/", "class": "x"])
        for name in [
            "::-webkit-slider-thumb", "::-webkit-foo:hover", "::-webkit-foo:not(:hover)",
            "::-webkit-scrollbar-thumb:horizontal", "::part(x)::-webkit-foo", ":-webkit-autofill",
            ":-webkit-full-screen", "::-webkit-input-placeholder", "::-webkit-file-upload-button",
        ] {
            let sheet = StyleSheet("input, \(name) { color: red }", viewportWidth: 100)
            #expect(sheet.style(for: field)["color"] == "red", "\(name)")
        }
        for name in [
            "::-moz-foo", "::-ms-clear", "::unknown", ":-webkit-slider-thumb", ":-moz-any-link",
            "::-webkit-foo.x", "::-webkit-foo:checked", "::-webkit-foo(a)", "::slotted(a)::-webkit-foo",
            "::-webkit-scrollbar:focus", "::placeholder:hover", ":-webkit-any()", ":-webkit-any(a b)",
        ] {
            #expect(ElementSelector(validating: "input, \(name)") == nil, "\(name)")
        }
        #expect(ElementSelector(":-webkit-any(a, b).x").matches(link))
        #expect(ElementSelector(":-webkit-any-link").matches(link))
        #expect(ElementSelector.serialized("a::-webkit-FOO") == "a::-webkit-foo")
        #expect(StyleSheet.supportsCondition("selector(::-webkit-foo)") == false)
        #expect(StyleSheet.supportsCondition("selector(::-webkit-input-placeholder)") == true)
        #expect(StyleSheet.supportsCondition("selector(:is(div, span))") == true)
        #expect(StyleSheet.supportsCondition("selector(:where(div, span))") == true)
        #expect(StyleSheet.supportsCondition("selector(:is(div, :unknown))") == false)
        #expect(StyleSheet.supportsCondition("selector(:where(div, :unknown))") == false)
        #expect(StyleSheet.supportsCondition("selector(:is(:unknown))") == false)
        #expect(StyleSheet.supportsCondition("selector(:is())") == false)
        #expect(StyleSheet.supportsCondition("selector(:where())") == false)
        #expect(StyleSheet.supportsCondition("selector(:is(div, :where(:unknown)))") == false)
        #expect(StyleSheet.supportsCondition("selector(:is(div, ))") == false)
        #expect(StyleSheet.supportsCondition("selector(:has(> :is(div, :unknown)))") == false)
        #expect(StyleSheet.supportsCondition("selector(:nth-child(2n of :is(div, :unknown)))") == false)
        #expect(StyleSheet.supportsCondition("selector(:is(div, ::-webkit-foo))") == false)
        #expect(StyleSheet.supportsCondition("selector(div, span)") == false)
        #expect(StyleSheet.supportsCondition("selector()") == false)
        #expect(ElementSelector(validating: ":is(div, :unknown)")?.matches(Node(tag: "div")) == true)
        #expect(ElementSelector(validating: ":where(div, :unknown)")?.matches(Node(tag: "div")) == true)

        let sheet = StyleSheet(
            "::-webkit-input-placeholder { color: red } ::-webkit-input-placeholder:hover { color: blue }",
            viewportWidth: 100
        )
        let placeholder = sheet.match(field, pseudoElement: "placeholder")
        #expect(sheet.style(for: placeholder, inheriting: [:])["color"] == "red")
        #expect(sheet.style(for: field)["color"] == nil)
    }

    @Test func structuralSelectorsCountLiveElementSiblingsByNamespaceAndType() {
        let parent = Node(tag: "div")
        let first = Node(tag: "a")
        let graphic = Node(tag: "a", namespace: .svg)
        let last = Node(tag: "a")
        let comment = Node(tag: "#comment")
        for child in [first, comment, graphic, Node(tag: "#text"), last] { parent.append(child) }

        let second = ElementSelector(":nth-child(2):nth-last-child(2)")
        let lastLink = ElementSelector(":nth-of-type(2):nth-last-of-type(1)")
        #expect(second.matches(graphic))
        #expect(ElementSelector(":only-of-type").matches(graphic))
        #expect(!ElementSelector(":first-child").matches(comment))
        #expect(lastLink.matches(last))

        parent.append(first)
        #expect(!second.matches(graphic))
        #expect(second.matches(last))
        #expect(lastLink.matches(first))
        parent.remove(last)
        #expect(ElementSelector(":only-child:only-of-type:first-child:last-of-type").matches(last))
        #expect(!lastLink.matches(last))
    }

    @Test func nthGrammarSeparatesSignsDimensionsAndOffsets() {
        let valid = [
            ("5n", "5n"), ("5N", "5n"), ("5n- 5", "5n-5"), ("-5n- 5", "-5n-5"),
            ("n + 5", "n+5"), ("-n - 5", "-n-5"), (" +1 ", "1"), ("even", "2n"),
        ]
        for (input, expected) in valid {
            #expect(ElementSelector.serialized(":nth-child(\(input))") == ":nth-child(\(expected))")
        }
        for input in ["5n- -5", "n- +5", "1 - n", "- 2n", "+2 n"] {
            #expect(ElementSelector.serialized(":nth-child(\(input))") == nil)
        }
    }

    @Test func selectorPreprocessingUsesOnlyCSSWhitespace() {
        let parent = Node(tag: "div", attributes: ["class": "a"])
        let child = Node(tag: "span", attributes: ["class": "b"])
        parent.append(child)

        #expect(ElementSelector(".a\u{000C}.b").matches(child))
        #expect(ElementSelector(validating: ".a\u{000B}.b") == nil)
        #expect(ElementSelector.serialized("item\0name") == "item\u{FFFD}name")
        #expect(ElementSelector.serialized("item\u{007F}") == nil)
        #expect(ElementSelector(validating: "#item\\\r\n") == nil)
        #expect(ElementSelector(#"#\0"#).matches(Node(tag: "p", attributes: ["id": "\u{FFFD}"])))
    }

    @Test func selectorBoundariesPreserveEscapedDelimiters() {
        let target = Node(tag: "p", attributes: ["id": "item "])
        let descendant = Node(tag: "span")
        target.append(descendant)
        #expect(ElementSelector(#"#item\ "#).matches(target))
        #expect(!ElementSelector("#item ").matches(target))
        #expect(ElementSelector(#"#item\  span"#).matches(descendant))
        #expect(ElementSelector.serialized(#"#a\\   , #b\  , #c\,"#) == #"#a\\, #b\ , #c\,"#)
        let sheet = StyleSheet(#"#item\  { color: purple; & > span { color: orange } }"#, viewportWidth: 320)
        #expect(sheet.style(for: target)["color"] == "purple")
        #expect(sheet.style(for: descendant)["color"] == "orange")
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
        for pseudo in ["::before::marker", "::after::marker"] {
            #expect(StyleSheet.supports("selector(li\(pseudo))"))
            #expect(StyleSheet.supportsCondition("selector(li\(pseudo))") == true)
            #expect(!ElementSelector("li\(pseudo)").matches(Node(tag: "li")))
        }
        for pseudo in ["::before::after", "::marker::marker", "::after::marker:hover", "::before:marker"] {
            #expect(!StyleSheet.supports("selector(li\(pseudo))"))
            #expect(StyleSheet.supportsCondition("selector(li\(pseudo))") == false)
        }
    }

    @Test func webkitDetailsMarkerPseudoElementMatches() {
        #expect(StyleSheet.supports("selector(summary::-webkit-details-marker)"))
        let summary = Node(tag: "summary")
        let sheet = StyleSheet(
            "summary::-webkit-details-marker { display: none; color: red; }",
            viewportWidth: 320
        )
        let style = sheet.style(
            for: sheet.match(summary, pseudoElement: "-webkit-details-marker"),
            inheriting: [:]
        )
        #expect(style["display"] == "none")
        #expect(style["color"] == "red")
    }

    @Test func detailsContentPseudoElementMatches() {
        #expect(StyleSheet.supports("selector(::details-content)"))
        #expect(StyleSheet.supports("selector(details::details-content)"))
        #expect(StyleSheet.supports("selector(details[open]::details-content)"))
        #expect(ElementSelector.pseudoElementName("::details-content") == "details-content")

        let closed = Node(tag: "details")
        let opened = Node(tag: "details", attributes: ["open": ""])
        let sheet = StyleSheet(
            """
            details::details-content { padding: 12px; color: navy; }
            details[open]::details-content { background-color: ivory; }
            """,
            viewportWidth: 320
        )

        let closedStyle = sheet.style(
            for: sheet.match(closed, pseudoElement: "details-content"),
            inheriting: [:]
        )
        #expect(closedStyle["padding-top"] == "12px")
        #expect(closedStyle["color"] == "navy")
        #expect(closedStyle["background-color"] == nil)

        let openStyle = sheet.style(
            for: sheet.match(opened, pseudoElement: "details-content"),
            inheriting: [:]
        )
        #expect(openStyle["padding-top"] == "12px")
        #expect(openStyle["color"] == "navy")
        #expect(openStyle["background-color"] == "ivory")
    }

    @Test func formControlPartPseudoElementsMatch() {
        #expect(StyleSheet.supports("selector(input::file-selector-button)"))
        #expect(StyleSheet.supports("selector(input::-webkit-file-upload-button)"))
        #expect(StyleSheet.supports("selector(input::-webkit-slider-thumb)"))
        #expect(StyleSheet.supports("selector(input::-webkit-slider-runnable-track)"))
        #expect(StyleSheet.supports("selector(progress::-webkit-progress-bar)"))
        #expect(StyleSheet.supports("selector(progress::-webkit-progress-value)"))

        let sheet = StyleSheet(
            """
            input::file-selector-button { background: navy; color: white; }
            input::-webkit-file-upload-button { border-radius: 4px; }
            input::-webkit-slider-runnable-track { background: gray; height: 8px; }
            input::-webkit-slider-thumb { background: red; width: 20px; height: 20px; }
            progress::-webkit-progress-bar { background: silver; }
            progress::-webkit-progress-value { background: lime; }
            """,
            viewportWidth: 320
        )
        let input = Node(tag: "input")
        let progress = Node(tag: "progress")

        let fileStyle = sheet.style(
            for: sheet.match(input, pseudoElement: "file-selector-button"),
            inheriting: [:]
        )
        #expect(fileStyle["background-color"] == "navy")
        #expect(fileStyle["color"] == "white")
        #expect(fileStyle["border-top-left-radius"] == "4px")

        let trackStyle = sheet.style(
            for: sheet.match(input, pseudoElement: "-webkit-slider-runnable-track"),
            inheriting: [:]
        )
        #expect(trackStyle["background-color"] == "gray")
        #expect(trackStyle["height"] == "8px")

        let thumbStyle = sheet.style(
            for: sheet.match(input, pseudoElement: "-webkit-slider-thumb"),
            inheriting: [:]
        )
        #expect(thumbStyle["background-color"] == "red")
        #expect(thumbStyle["width"] == "20px")
        #expect(thumbStyle["height"] == "20px")

        let barStyle = sheet.style(
            for: sheet.match(progress, pseudoElement: "-webkit-progress-bar"),
            inheriting: [:]
        )
        #expect(barStyle["background-color"] == "silver")

        let valueStyle = sheet.style(
            for: sheet.match(progress, pseudoElement: "-webkit-progress-value"),
            inheriting: [:]
        )
        #expect(valueStyle["background-color"] == "lime")
    }

    @Test func modalPseudoClassMatchesOnlyOpenModalDialogs() throws {
        let document = Node.htmlDocument(title: nil)
        let body = try #require(document.descendants.first { $0.tag == "body" })
        let closed = Node(tag: "dialog")
        let nonModal = Node(tag: "dialog", attributes: ["open": ""])
        let modal = Node(tag: "dialog", attributes: ["open": ""])
        let plain = Node(tag: "div", attributes: ["open": ""])
        body.append(closed)
        body.append(nonModal)
        body.append(modal)
        body.append(plain)

        let selector = try #require(ElementSelector(validating: "dialog:modal"))
        #expect(ElementSelector.serialized("dialog:modal") == "dialog:modal")
        #expect(Selector("dialog:modal").specificity == 101)

        #expect(!selector.matches(closed))
        #expect(!selector.matches(nonModal))
        #expect(!selector.matches(modal))
        #expect(!selector.matches(plain))

        modal.setModalDialog(true)
        #expect(selector.matches(modal))
        #expect(!selector.matches(nonModal))
        #expect(!selector.matches(closed))
        #expect(!ElementSelector(":modal").matches(plain))

        let sheet = StyleSheet(
            "dialog { color: blue } dialog:modal { color: green }",
            viewportWidth: 800
        )
        #expect(sheet.style(for: nonModal)["color"] == "blue")
        #expect(sheet.style(for: modal)["color"] == "green")

        // Removing the open attribute clears modal state.
        modal.removeAttribute("open")
        #expect(!selector.matches(modal))
        #expect(document.topModalDialog == nil)

        // Re-opening as modal then disconnecting clears modal state.
        modal.setAttribute("open", value: "")
        modal.setModalDialog(true)
        #expect(selector.matches(modal))
        body.remove(modal)
        #expect(!selector.matches(modal))
        #expect(document.topModalDialog == nil)
    }

    @Test func fullscreenPseudoClassAndTopLayerFollowConnectionAndActivationOrder() throws {
        let document = Node.htmlDocument(title: nil)
        let body = try #require(document.descendants.first { $0.tag == "body" })
        let dialog = Node(tag: "dialog", attributes: ["open": ""])
        let first = Node(tag: "div")
        let second = Node(tag: "section")
        body.append(dialog)
        body.append(first)
        body.append(second)
        dialog.setModalDialog(true)

        let fullscreen = try #require(ElementSelector(validating: ":fullscreen"))
        #expect(!fullscreen.matches(first))
        document.setFullscreenElement(first)
        #expect(document.fullscreenElement === first)
        #expect(fullscreen.matches(first))
        #expect(
            document.topLayerElements.map(ObjectIdentifier.init) == [
                ObjectIdentifier(dialog), ObjectIdentifier(first),
            ]
        )

        // A new request replaces the element and moves it to the top layer's end.
        document.setFullscreenElement(second)
        #expect(!fullscreen.matches(first))
        #expect(fullscreen.matches(second))
        #expect(
            document.topLayerElements.map(ObjectIdentifier.init) == [
                ObjectIdentifier(dialog), ObjectIdentifier(second),
            ]
        )

        body.remove(second)
        #expect(document.fullscreenElement == nil)
        #expect(document.topLayerElements.map(ObjectIdentifier.init) == [ObjectIdentifier(dialog)])
    }

    @Test func siblingSelectorsTrackAppendRemoveAndDirectChildrenMutations() {
        let parent = Node(tag: "div")
        let first = Node(tag: "p")
        parent.append(first)
        #expect(ElementSelector("p:only-child").matches(first))
        #expect(ElementSelector("p:only-of-type").matches(first))
        #expect(ElementSelector("p:nth-child(1)").matches(first))
        #expect(ElementSelector("p:nth-last-child(1)").matches(first))

        let middle = Node(tag: "span")
        let second = Node(tag: "p")
        parent.append(Node(tag: "#text", data: " "))
        parent.append(middle)
        parent.append(second)
        #expect(!ElementSelector("p:only-child").matches(first))
        #expect(!ElementSelector("p:only-of-type").matches(first))
        #expect(ElementSelector("span:only-of-type").matches(middle))
        #expect(ElementSelector("p:nth-child(3)").matches(second))
        #expect(ElementSelector("p:nth-of-type(2)").matches(second))
        #expect(ElementSelector("p:nth-last-of-type(2)").matches(first))
        #expect(ElementSelector("span + p").matches(second))
        #expect(ElementSelector("p ~ p").matches(second))
        #expect(ElementSelector("p:has(+ span)").matches(first))
        #expect(ElementSelector("p:has(~ p)").matches(first))

        // Direct children array mutation (as used by the HTML parser) must invalidate sibling indices.
        let inserted = Node(tag: "em")
        inserted.parent = parent
        parent.children.insert(inserted, at: 0)
        #expect(ElementSelector("em:first-child").matches(inserted))
        #expect(ElementSelector("p:nth-child(2)").matches(first))
        #expect(ElementSelector("p:nth-child(4)").matches(second))
        #expect(ElementSelector("em + p").matches(first))
        #expect(ElementSelector("em:has(+ p)").matches(inserted))

        parent.children.remove(at: 0)
        inserted.parent = nil
        #expect(ElementSelector("p:first-child").matches(first))
        #expect(ElementSelector("p:nth-child(3)").matches(second))

        parent.remove(middle)
        #expect(ElementSelector("p + p").matches(second))
        #expect(!ElementSelector("span + p").matches(second))
        #expect(ElementSelector("p:nth-child(2)").matches(second))
    }

    @Test func combinatorsWithMultipleIntermediateCandidatesMatchWithoutDroppingPaths() {
        let outer = Node(tag: "section")
        let outerBox = Node(tag: "div", attributes: ["class": "box"])
        let innerBox = Node(tag: "div", attributes: ["class": "box"])
        let leaf = Node(tag: "span", attributes: ["class": "leaf"])
        outer.append(outerBox)
        outerBox.append(innerBox)
        innerBox.append(leaf)
        #expect(ElementSelector("section > .box .leaf").matches(leaf))
        #expect(ElementSelector("section .box .leaf").matches(leaf))
        #expect(!ElementSelector("article .box .leaf").matches(leaf))

        let row = Node(tag: "div")
        let lead = Node(tag: "a")
        let firstB = Node(tag: "b")
        let secondB = Node(tag: "b")
        let tail = Node(tag: "c")
        row.append(lead)
        row.append(firstB)
        row.append(secondB)
        row.append(tail)
        #expect(ElementSelector("a + b ~ c").matches(tail))
        #expect(ElementSelector("a ~ b ~ c").matches(tail))
        #expect(!ElementSelector("i + b ~ c").matches(tail))
    }

    @Test func slottedSelectorsParseSerializeMatchAndCascadeAcrossShadowTrees() throws {
        #expect(
            ElementSelector.serialized("::slotted(:is([closed], [closed=\"true\"]))")
                == "::slotted(:is([closed], [closed=\"true\"]))"
        )
        #expect(ElementSelector.serialized("::slotted(*)") == "::slotted(*)")
        #expect(
            ElementSelector.serialized("slot[name=\"header\"]::slotted(.item)")
                == "slot[name=\"header\"]::slotted(.item)"
        )
        for invalid in [
            "::slotted()", "::slotted(div p)", "::slotted(a, b)", "::slotted(p::before)",
            "::slotted(.a):hover",
        ] {
            #expect(ElementSelector(validating: invalid) == nil, "\(invalid)")
        }

        let document = Node(tag: "#document")
        let host = Node(tag: "x-panel")
        document.append(host)
        let shadow = try #require(host.attachShadow(.init(mode: .open)))
        let headerSlot = Node(tag: "slot", attributes: ["name": "header"])
        let defaultSlot = Node(tag: "slot")
        shadow.append(headerSlot)
        shadow.append(defaultSlot)

        let heading = Node(tag: "h2", attributes: ["slot": "header", "class": "item"])
        let closedItem = Node(tag: "div", attributes: ["closed": "true"])
        let openItem = Node(tag: "div", attributes: ["class": "item"])
        host.append(heading)
        host.append(closedItem)
        host.append(openItem)

        let outer = StyleSheet(
            """
            h2.item { color: navy; border-top-width: 2px !important; padding-top: revert-rule; }
            """,
            viewportWidth: 800
        )
        let inner = StyleSheet(
            """
            ::slotted(*) { padding-top: 4px; color: gray; }
            slot[name="header"]::slotted(.item) { color: crimson; padding-left: 8px; border-top-width: 6px !important; }
            ::slotted(:is([closed], [closed="true"])) { display: none; }
            ::slotted(.item:hover) { opacity: 0.5; }
            """,
            viewportWidth: 800
        )
        let scoped = outer.withShadowSheets([ObjectIdentifier(shadow): inner])

        // Normal outer declaration overrides inner ::slotted(); inner !important overrides outer !important.
        // An outer revert-rule continues with the inner rules.
        let headingStyle = scoped.style(for: heading)
        #expect(headingStyle["color"] == "navy")
        #expect(headingStyle["padding-left"] == "8px")
        #expect(headingStyle["padding-top"] == "4px")
        #expect(headingStyle["border-top-width"] == "6px")

        #expect(scoped.style(for: closedItem)["display"] == "none")
        #expect(scoped.style(for: openItem)["display"] == nil)
        #expect(scoped.style(for: openItem)["color"] == "gray")
        #expect(scoped.style(for: openItem)["padding-left"] == nil)

        var actions = scoped.userActionMatcher(in: document)
        openItem.userActionState = .hover
        #expect(actions.changedElements(for: .hover).contains { $0 === openItem })
        #expect(scoped.style(for: openItem)["opacity"] == "0.5")
    }

    @Test func partSelectorsParseSerializeMatchExportAndCascadeAcrossShadowTrees() throws {
        #expect(ElementSelector.serialized("x-card::part(action)") == "x-card::part(action)")
        #expect(ElementSelector.serialized("x-card::part(action primary)") == "x-card::part(action primary)")
        #expect(
            ElementSelector.serialized("x-card::part(action):hover") == "x-card::part(action):hover"
        )
        #expect(
            ElementSelector.serialized("x-card::part(action):focus-visible")
                == "x-card::part(action):focus-visible"
        )
        for invalid in [
            "::part()", "::part(a, b)", "::part(a).extra", "::part(a) span", "::part(a):first-child",
        ] {
            #expect(ElementSelector(validating: invalid) == nil, "\(invalid)")
        }

        let document = Node(tag: "#document")
        let outerHost = Node(tag: "x-card")
        document.append(outerHost)
        let outerShadow = try #require(outerHost.attachShadow(.init(mode: .open)))
        let innerHost = Node(tag: "x-control", attributes: ["exportparts": "badge: outer-badge"])
        let actionButton = Node(tag: "button", attributes: ["part": "action primary"])
        outerShadow.append(innerHost)
        outerShadow.append(actionButton)

        let innerShadow = try #require(innerHost.attachShadow(.init(mode: .open)))
        let badge = Node(tag: "span", attributes: ["part": "badge"])
        innerShadow.append(badge)

        let docSheet = StyleSheet(
            """
            x-card::part(action primary) { color: green; margin-top: 10px !important; }
            x-card::part(action):hover { opacity: 0.7; }
            x-card::part(action):focus-visible { outline-width: 3px; }
            x-card::part(outer-badge) { color: purple; padding-top: 5px; }
            x-card::part(outer-badge) { color: revert-rule; padding-top: revert-layer; }
            x-card::part(missing) { color: orange; }
            """,
            viewportWidth: 800
        )
        let outerShadowSheet = StyleSheet(
            "button { color: blue; margin-top: 2px !important; }",
            viewportWidth: 800
        )
        let innerShadowSheet = StyleSheet("span { color: gray; padding-top: 1px; }", viewportWidth: 800)
        let scoped = docSheet.withShadowSheets([
            ObjectIdentifier(outerShadow): outerShadowSheet,
            ObjectIdentifier(innerShadow): innerShadowSheet,
        ])

        // Outer normal ::part() overrides inner normal rule; inner !important overrides outer !important.
        let buttonStyle = scoped.style(for: actionButton)
        #expect(buttonStyle["color"] == "green")
        #expect(buttonStyle["margin-top"] == "2px")
        #expect(buttonStyle["opacity"] == nil)
        // revert-rule stays with the other ::part() rule; revert-layer leaves the outer context.
        #expect(scoped.style(for: badge)["color"] == "purple")
        #expect(scoped.style(for: badge)["padding-top"] == "1px")

        var actions = scoped.userActionMatcher(in: document)
        actionButton.userActionState = [.hover, .focusVisible]
        #expect(actions.changedElements(for: .hover).contains { $0 === actionButton })
        #expect(scoped.style(for: actionButton)["opacity"] == "0.7")
        #expect(scoped.style(for: actionButton)["outline-width"] == "3px")
    }

    @Test func dirPseudoClassEvaluatesInheritedExplicitAndAutoDirectionality() throws {
        #expect(ElementSelector.serialized(":dir(ltr)") == ":dir(ltr)")
        #expect(ElementSelector.serialized(":dir(rtl)") == ":dir(rtl)")
        #expect(ElementSelector(validating: ":dir(unknown)") != nil)
        for invalid in [":dir()", ":dir(  )", ":dir(ltr rtl)", ":dir(123)"] {
            #expect(ElementSelector(validating: invalid) == nil, "\(invalid)")
        }

        let document = Node(tag: "#document")
        let html = Node(tag: "html")
        let rtlSection = Node(tag: "section", attributes: ["dir": "RTL"])
        let inheritedChild = Node(tag: "p")
        let ltrOverride = Node(tag: "span", attributes: ["dir": "ltr"])
        let autoRTL = Node(tag: "div", attributes: ["dir": "auto"])
        autoRTL.append(Node(tag: "#text", data: "123 \u{05E9}\u{05DC}\u{05D5}\u{05DD}"))
        let autoLTR = Node(tag: "div", attributes: ["dir": "auto"])
        autoLTR.append(Node(tag: "#text", data: "456 hello"))
        let autoEmpty = Node(tag: "div", attributes: ["dir": "auto"])

        document.append(html)
        html.append(rtlSection)
        rtlSection.append(inheritedChild)
        inheritedChild.append(ltrOverride)
        html.append(autoRTL)
        html.append(autoLTR)
        html.append(autoEmpty)

        // Shadow tree inherits host directionality via the flat tree.
        let shadowHost = Node(tag: "div", attributes: ["dir": "rtl"])
        html.append(shadowHost)
        let shadow = try #require(shadowHost.attachShadow(.init(mode: .open)))
        let shadowChild = Node(tag: "p")
        shadow.append(shadowChild)

        let ltr = ElementSelector(":dir(ltr)")
        let rtl = ElementSelector(":dir(rtl)")
        #expect(ltr.matches(html))
        #expect(!rtl.matches(html))
        #expect(rtl.matches(rtlSection))
        #expect(rtl.matches(inheritedChild))
        #expect(!ltr.matches(inheritedChild))
        #expect(ltr.matches(ltrOverride))
        #expect(!rtl.matches(ltrOverride))
        #expect(rtl.matches(autoRTL))
        #expect(ltr.matches(autoLTR))
        #expect(ltr.matches(autoEmpty))
        #expect(rtl.matches(shadowChild))
        #expect(!ElementSelector(":dir(unknown)").matches(html))

        // HTML §2.6.8: dir="auto" inspects controlValue for <textarea> and
        // auto-capable <input> types (text, search, tel, url, email).
        let inputRTL = Node(
            tag: "input",
            attributes: ["dir": "auto", "value": "123 \u{05E9}\u{05DC}\u{05D5}\u{05DD}"]
        )
        let inputSearchRTL = Node(
            tag: "input",
            attributes: [
                "dir": "auto", "type": "search", "value": "\u{0645}\u{0631}\u{062D}\u{0628}\u{0627}",
            ]
        )
        let inputTelRTL = Node(
            tag: "input",
            attributes: ["dir": "auto", "type": "tel", "value": "\u{05E9}\u{05DC}\u{05D5}\u{05DD}"]
        )
        let inputTelDefault = Node(
            tag: "input",
            attributes: ["type": "tel", "value": "\u{05E9}\u{05DC}\u{05D5}\u{05DD}"]
        )
        let inputURLLTR = Node(
            tag: "input",
            attributes: [
                "dir": "auto", "type": "url",
                "value": "https://example.test/\u{05E9}\u{05DC}\u{05D5}\u{05DD}",
            ]
        )
        let inputEmailRTL = Node(
            tag: "input",
            attributes: ["dir": "auto", "type": "email", "value": "\u{05D0}@example.test"]
        )
        let inputPassword = Node(
            tag: "input",
            attributes: ["dir": "auto", "type": "password", "value": "\u{05E9}\u{05DC}\u{05D5}\u{05DD}"]
        )
        let inputEmpty = Node(tag: "input", attributes: ["dir": "auto", "type": "text", "value": ""])
        let inputExplicitLTR = Node(
            tag: "input",
            attributes: ["dir": "ltr", "value": "\u{05E9}\u{05DC}\u{05D5}\u{05DD}"]
        )
        let inputIsolated = Node(
            tag: "input",
            attributes: [
                "dir": "auto", "type": "text",
                "value": "\u{2066}\u{05E9}\u{05DC}\u{05D5}\u{05DD}\u{2069} abc",
            ]
        )

        let textarea = Node(tag: "textarea", attributes: ["dir": "auto"])
        textarea.append(Node(tag: "#text", data: "\u{05E9}\u{05DC}\u{05D5}\u{05DD}"))
        let textareaEmpty = Node(tag: "textarea", attributes: ["dir": "auto"])
        let bdiParent = Node(tag: "div", attributes: ["dir": "auto"])
        let bdiChild = Node(tag: "bdi")
        bdiChild.append(Node(tag: "#text", data: "\u{05E9}\u{05DC}\u{05D5}\u{05DD}"))
        bdiParent.append(bdiChild)
        bdiParent.append(Node(tag: "#text", data: "hello"))

        for node in [
            inputRTL, inputSearchRTL, inputTelRTL, inputTelDefault, inputURLLTR, inputEmailRTL,
            inputPassword, inputEmpty, inputExplicitLTR, inputIsolated, textarea, textareaEmpty,
            bdiParent,
        ] {
            html.append(node)
        }

        #expect(rtl.matches(inputRTL))
        #expect(rtl.matches(inputSearchRTL))
        #expect(rtl.matches(inputTelRTL))
        #expect(ltr.matches(inputTelDefault))
        #expect(ltr.matches(inputURLLTR))
        #expect(rtl.matches(inputEmailRTL))
        #expect(ltr.matches(inputPassword))
        #expect(ltr.matches(inputEmpty))
        #expect(ltr.matches(inputExplicitLTR))
        #expect(ltr.matches(inputIsolated))
        #expect(ltr.matches(bdiParent))
        #expect(rtl.matches(bdiChild))

        #expect(rtl.matches(textarea))
        #expect(ltr.matches(textareaEmpty))

        // Live controlValue mutation updates :dir() matching without touching child text nodes.
        textarea.setControlValue("hello world")
        #expect(ltr.matches(textarea))
        #expect(!rtl.matches(textarea))
        inputRTL.setControlValue("updated")
        #expect(ltr.matches(inputRTL))
        #expect(!rtl.matches(inputRTL))
        textareaEmpty.setControlValue("123 \u{0645}\u{0631}\u{062D}\u{0628}\u{0627}")
        #expect(rtl.matches(textareaEmpty))
        #expect(!ltr.matches(textareaEmpty))

        // Verify :dir() registers .controlValue dependency for live style invalidation.
        let dirSheet = StyleSheet(":dir(rtl) { color: red; }", viewportWidth: 800)
        #expect(dirSheet.userActions.contains(.controlValue))
        #expect(dirSheet.attributeSelectorNames.contains("dir"))
        #expect(dirSheet.attributeSelectorNames.contains("type"))
        #expect(dirSheet.attributeSelectorNames.contains("value"))
    }

    @Test func langMatchesInheritedAndSubtaggedLanguageRanges() throws {
        let html = Node(tag: "html", attributes: ["lang": "fr"])
        let englishWord = Node(tag: "div", attributes: ["lang": "english"])
        let british = Node(tag: "div", attributes: ["lang": "en-GB"])
        let child = Node(tag: "p")
        let cleared = Node(tag: "span", attributes: ["lang": ""])
        let extended = Node(tag: "div", attributes: ["lang": "en-Latn-US"])
        let nullXMLLang = Node(tag: "div", attributes: ["lang": "fr", "xml:lang": "de-AT"])
        let xmlLang = Node(tag: "div", attributes: ["lang": "fr"])
        xmlLang.updateAttribute(
            QualifiedName("lang", namespace: QualifiedName.xml, prefix: "xml"),
            value: .unicode("de-AT")
        )
        let shadowHost = Node(tag: "div", attributes: ["lang": "es-MX"])
        let shadow = try #require(shadowHost.attachShadow(.init(mode: .open)))
        let shadowChild = Node(tag: "p")

        html.append(englishWord)
        html.append(british)
        british.append(child)
        child.append(cleared)
        html.append(extended)
        html.append(nullXMLLang)
        html.append(xmlLang)
        html.append(shadowHost)
        shadow.append(shadowChild)

        let langEn = ElementSelector(":lang(en)")
        #expect(!langEn.matches(html))
        #expect(!langEn.matches(englishWord))
        #expect(langEn.matches(british))
        #expect(langEn.matches(child))
        #expect(!langEn.matches(cleared))
        #expect(ElementSelector(":lang(EN-us)").matches(extended))
        #expect(ElementSelector(":lang(\"*-US\")").matches(extended))
        #expect(!ElementSelector(":lang(de)").matches(nullXMLLang))
        #expect(ElementSelector(":lang(fr)").matches(nullXMLLang))
        #expect(ElementSelector(":lang(fr, de)").matches(xmlLang))
        #expect(ElementSelector(":lang(es)").matches(shadowChild))
        #expect(Selector.list(":lang()").isEmpty)
        #expect(Selector.list(":lang(\"\")").isEmpty)
        #expect(Selector.list(":lang(en,)").isEmpty)

        // |= matches exact value or hyphen-separated prefix, case-sensitively on class.
        let dashDiv = Node(tag: "div", attributes: ["class": "widget-tree"])
        let upperDiv = Node(tag: "div", attributes: ["class": "WIDGET"])
        let dashSelector = ElementSelector("[class|=widget]")
        #expect(dashSelector.matches(dashDiv))
        #expect(!dashSelector.matches(upperDiv))
    }

    @Test(arguments: [
        ("/* 1 */p/* 2 */.a/* 3 */", true), ("div/**/ > /**/p", true), ("div /**/ p", true),
        (":not(/**/div/**/)", true), ("p/**//**/.a", true), ("[title='/**/']", true),
        ("p:nth-child(2n/**/-1)", true), ("p:nth-child(odd/**/of/**/p)", true),
        ("p:nth-child(1 of .a/**/b)", false), ("[class=A/**/i]", true), ("p:is(p/**/a)", false),
        ("div/**/p", false), ("p /**/.a", false), ("#/**/x", false), (":not/**/(div)", false),
    ])
    func commentsSeparateTokensWithoutCombiningThem(selector: String, matches: Bool) {
        let parent = Node(tag: "div")
        let p = Node(tag: "p", attributes: ["class": "a", "id": "x", "title": "/**/"])
        parent.append(p)
        #expect(ElementSelector(selector).matches(p) == matches)
        let sheet = StyleSheet("\(selector) { color: red }", viewportWidth: 800)
        #expect((sheet.style(for: p)["color"] != nil) == matches)
    }

    @Test func emptyIgnoresCommentsProcessingInstructionsAndEmptyText() {
        let empty = ElementSelector(":empty")
        let p = Node(tag: "p")
        #expect(empty.matches(p))

        p.append(Node(tag: "#comment", data: "note"))
        #expect(empty.matches(p))

        p.append(Node(tag: "#processing-instruction", data: "target data"))
        #expect(empty.matches(p))

        let emptyText = Node(tag: "#text", data: "")
        p.append(emptyText)
        #expect(empty.matches(p))

        let whitespace = Node(tag: "#text", data: " ")
        p.append(whitespace)
        #expect(!empty.matches(p))

        p.remove(whitespace)
        #expect(empty.matches(p))

        p.append(Node(tag: "span"))
        #expect(!empty.matches(p))
    }

    @Test(
        "Quirks mode matches class and ID selectors ASCII case-insensitively across indexes and Bloom filter"
    )
    func quirksModeClassAndIDMatching() {
        func makeTree(quirks: Bool) -> (
            document: Node, parent: Node, child: Node, nonASCII: Node, mixedASCII: Node
        ) {
            let document = Node(tag: "#document")
            document.quirksMode = quirks
            let parent = Node(tag: "div", attributes: ["class": "outer", "id": "rootid"])
            let child = Node(tag: "span", attributes: ["class": "alpha beta", "id": "target"])
            let nonASCII = Node(tag: "p", attributes: ["class": "café"])
            let mixedASCII = Node(tag: "p", attributes: ["class": "Café"])
            document.append(parent)
            parent.append(child)
            parent.append(nonASCII)
            parent.append(mixedASCII)
            return (document, parent, child, nonASCII, mixedASCII)
        }

        let sheet = StyleSheet(
            """
            .ALPHA { color: rgb(1, 0, 0); }
            #TARGET { background-color: rgb(2, 0, 0); }
            .OUTER .BETA { border-top-color: rgb(3, 0, 0); }
            #RootID .Alpha#Target { border-bottom-color: rgb(4, 0, 0); }
            .cafÉ { outline-color: rgb(5, 0, 0); }
            .CAFé { border-left-color: rgb(6, 0, 0); }
            """,
            viewportWidth: 800
        )

        let quirks = makeTree(quirks: true)
        #expect(ElementSelector(".ALPHA").matches(quirks.child))
        #expect(ElementSelector("#TARGET").matches(quirks.child))
        #expect(ElementSelector(".OUTER .BETA").matches(quirks.child))
        #expect(ElementSelector("#RootID .Alpha#Target").matches(quirks.child))
        #expect(!ElementSelector(".cafÉ").matches(quirks.nonASCII))
        #expect(ElementSelector(".CAFé").matches(quirks.mixedASCII))
        let quirksStyle = sheet.style(for: quirks.child)
        #expect(quirksStyle["color"] == "rgb(1, 0, 0)")
        #expect(quirksStyle["background-color"] == "rgb(2, 0, 0)")
        #expect(quirksStyle["border-top-color"] == "rgb(3, 0, 0)")
        #expect(quirksStyle["border-bottom-color"] == "rgb(4, 0, 0)")
        #expect(sheet.style(for: quirks.nonASCII)["outline-color"] == nil)
        #expect(sheet.style(for: quirks.mixedASCII)["border-left-color"] == "rgb(6, 0, 0)")

        let standards = makeTree(quirks: false)
        #expect(!ElementSelector(".ALPHA").matches(standards.child))
        #expect(!ElementSelector("#TARGET").matches(standards.child))
        #expect(!ElementSelector(".OUTER .BETA").matches(standards.child))
        let standardsStyle = sheet.style(for: standards.child)
        #expect(standardsStyle["color"] == nil)
        #expect(standardsStyle["background-color"] == nil)
        #expect(standardsStyle["border-top-color"] == nil)
        #expect(standardsStyle["border-bottom-color"] == nil)
        #expect(sheet.style(for: standards.mixedASCII)["border-left-color"] == nil)
    }

    @Test func repeatedClassChecksKeepWhitespaceAndQuirksSemantics() {
        let document = Node(tag: "#document")
        let node = Node(
            tag: "div",
            attributes: ["class": "alpha\tbeta Café K state-a density-tight mode-card tone-blue"]
        )
        document.append(node)
        let sheet = StyleSheet(
            """
            .alpha.beta { color: rgb(1, 0, 0) }
            .beta.alpha { background-color: rgb(2, 0, 0) }
            .beta.missing { width: 9px }
            .beta.K { width: 8px }
            .Café.beta { outline-color: rgb(3, 0, 0) }
            """,
            viewportWidth: 800
        )
        let standard = sheet.style(for: node)
        #expect(standard["color"] == "rgb(1, 0, 0)")
        #expect(standard["background-color"] == "rgb(2, 0, 0)")
        #expect(standard["width"] == nil)
        #expect(standard["outline-color"] == "rgb(3, 0, 0)")

        document.quirksMode = true
        node.setAttribute(
            "class",
            value: "ALPHA beta Café state-a density-tight mode-card tone-blue"
        )
        let quirks = sheet.style(for: node)
        #expect(quirks["color"] == "rgb(1, 0, 0)")
        #expect(quirks["background-color"] == "rgb(2, 0, 0)")
        #expect(quirks["outline-color"] == "rgb(3, 0, 0)")

        node.setAttribute(
            "class",
            value: "ALPHA beta cafÉ state-a density-tight mode-card tone-blue"
        )
        #expect(sheet.style(for: node)["outline-color"] == nil)
    }

    @Test func mediaPseudoClassesMatchHTMLMediaElementsAndDefaults() throws {
        let document = Node.htmlDocument(title: nil)
        let body = try #require(document.descendants.first { $0.tag == "body" })
        let video = Node(tag: "video")
        let mutedAudio = Node(tag: "audio", attributes: ["muted": ""])
        let div = Node(tag: "div", attributes: ["muted": ""])
        let svgVideo = Node(tag: "video", namespace: .svg, attributes: ["muted": ""])
        for node in [video, mutedAudio, div, svgVideo] { body.append(node) }

        let cases: [(String, MediaPlaybackPseudoState)] = [
            (":playing", .playing), (":paused", .paused), (":seeking", .seeking),
            (":buffering", .buffering), (":stalled", .stalled), (":muted", .muted),
            (":volume-locked", .volumeLocked),
        ]

        // All 7 parse, serialize, carry pseudo-class specificity, and pass selector support checks.
        for (pseudo, _) in cases {
            #expect(ElementSelector.serialized(pseudo) == pseudo)
            #expect(ElementSelector.supports(pseudo))
            #expect(Selector(pseudo).specificity == 100)
            #expect(!ElementSelector(pseudo).matches(div))
            #expect(!ElementSelector(pseudo).matches(svgVideo))
        }

        // Unsynced HTML media elements default to :paused and mirror the muted content attribute.
        #expect(ElementSelector(":paused").matches(video))
        #expect(!ElementSelector(":playing").matches(video))
        #expect(!ElementSelector(":muted").matches(video))
        #expect(ElementSelector(":paused").matches(mutedAudio))
        #expect(ElementSelector(":muted").matches(mutedAudio))

        // Synced state drives each pseudo-class bit independently on both <video> and <audio>.
        let sheet = StyleSheet(
            "video:playing { color: rgb(1, 2, 3) } video:paused { color: rgb(4, 5, 6) }",
            viewportWidth: 800
        )
        #expect(sheet.style(for: video)["color"] == "rgb(4, 5, 6)")
        for (pseudo, bit) in cases {
            video.mediaPlaybackState = bit
            mutedAudio.mediaPlaybackState = bit
            for (otherPseudo, otherBit) in cases {
                #expect(ElementSelector(otherPseudo).matches(video) == (otherBit == bit))
                #expect(ElementSelector(otherPseudo).matches(mutedAudio) == (otherBit == bit))
            }
            #expect(!ElementSelector(pseudo).matches(div))
            #expect(!ElementSelector(pseudo).matches(svgVideo))
        }
        video.mediaPlaybackState = [.playing, .buffering]
        #expect(ElementSelector(":playing").matches(video))
        #expect(ElementSelector(":buffering").matches(video))
        #expect(!ElementSelector(":paused").matches(video))
        #expect(sheet.style(for: video)["color"] == "rgb(1, 2, 3)")
    }

    @Test func cssIdentifierHandlesASCIIEscapesAndNonASCII() {
        #expect(cssIdentifier("alpha") == "alpha")
        #expect(cssIdentifier("Font_Name-2") == "Font_Name-2")
        #expect(cssIdentifier("-webkit-box") == "-webkit-box")
        #expect(cssIdentifier("--custom-1") == "--custom-1")
        #expect(cssIdentifier("_private") == "_private")

        #expect(cssIdentifier("") == nil)
        #expect(cssIdentifier("-") == nil)
        #expect(cssIdentifier("-0") == nil)
        #expect(cssIdentifier("1abc") == nil)
        #expect(cssIdentifier("a b") == nil)
        #expect(cssIdentifier("a:b") == nil)

        #expect(cssIdentifier("a\\3a b") == "a:b")
        #expect(cssIdentifier("\\31 23") == "123")
        #expect(cssIdentifier("-\\30 x") == "-0x")
        #expect(cssIdentifier("a\\") == "a\u{FFFD}")
        #expect(cssIdentifier("café") == "café")
        #expect(cssIdentifier("-é") == "-é")
        #expect(cssIdentifier("ae\u{0301}") == "ae\u{0301}")

        let el = Node(tag: "div", attributes: ["class": "a:b café"])
        #expect(ElementSelector(".a\\3a b").matches(el))
        #expect(ElementSelector(".café").matches(el))
        #expect(ElementSelector(".a\\3a b.café").matches(el))
    }
}
