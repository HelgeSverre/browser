import Testing

@testable import CSS
@testable import DOM

@Suite("Scoping :host-context(), :target-within, and :heading / :heading()")
struct ScopingAndHeadingSelectorTests {
    @Test(":host-context() matches inclusive outer and flat-tree ancestors of a shadow host only")
    func hostContextMatchesShadowHostAncestors() throws {
        let doc = Node(tag: "#document")
        let html = Node(tag: "html")
        let body = Node(tag: "body", attributes: ["class": "theme-dark"])
        let wrapper = Node(tag: "section", attributes: ["data-mode": "compact"])
        let host = Node(tag: "my-card", attributes: ["class": "featured"])
        doc.append(html)
        html.append(body)
        body.append(wrapper)
        wrapper.append(host)

        let shadow = try #require(host.attachShadow(.init(mode: .open)))
        let inner = Node(tag: "div", attributes: ["class": "inner"])
        let innerHost = Node(tag: "sub-badge")
        shadow.append(inner)
        inner.append(innerHost)

        let innerShadow = try #require(innerHost.attachShadow(.init(mode: .open)))

        let docSheet = StyleSheet(
            """
            :host-context(.theme-dark) { background-color: rgb(9, 9, 9); }
            """,
            viewportWidth: 800
        )
        let hostShadowSheet = StyleSheet(
            """
            :host-context(.theme-dark) { color: rgb(1, 2, 3); }
            :host-context([data-mode="compact"]) .inner { margin-left: 12px; }
            :host-context(my-card.featured) { padding-top: 8px; }
            :host-context(.missing) { padding-bottom: 99px; }
            """,
            viewportWidth: 800
        )
        let nestedShadowSheet = StyleSheet(
            """
            :host-context(.inner) { margin-top: 4px; }
            :host-context(.theme-dark) { margin-bottom: 6px; }
            """,
            viewportWidth: 800
        )
        let scoped = docSheet.withShadowSheets([
            ObjectIdentifier(shadow): hostShadowSheet,
            ObjectIdentifier(innerShadow): nestedShadowSheet,
        ])

        // Shadow stylesheet rules match the shadow host and its shadow descendants.
        let hostStyle = scoped.style(for: host)
        #expect(hostStyle["color"] == "rgb(1, 2, 3)")
        #expect(hostStyle["padding-top"] == "8px")
        #expect(hostStyle["padding-bottom"] == nil)
        // Document-level :host-context() must never match outside a shadow tree.
        #expect(hostStyle["background-color"] == nil)

        let innerStyle = scoped.style(for: inner)
        #expect(innerStyle["margin-left"] == "12px")

        // Non-host elements in light DOM never match :host-context().
        let bodyStyle = scoped.style(for: body)
        #expect(bodyStyle["background-color"] == nil)

        // Nested shadow tree: inner shadow host sees outer shadow elements and outer light ancestors.
        let subStyle = scoped.style(for: innerHost)
        #expect(subStyle["margin-top"] == "4px")
        #expect(subStyle["margin-bottom"] == "6px")

        // Combinator or pseudo-element inside :host-context() is invalid.
        #expect(!StyleSheet.supports("selector(:host-context(.a .b))"))
        #expect(!StyleSheet.supports("selector(:host-context(::before))"))
        #expect(StyleSheet.supports("selector(:host-context(.theme-dark))"))
    }

    @Test(
        ":target-within matches target element, light ancestors, and flat-tree shadow ancestors, and tracks .target state"
    )
    func targetWithinMatchesAncestorsAndTracksState() throws {
        let doc = Node(tag: "#document")
        let html = Node(tag: "html")
        let body = Node(tag: "body")
        let section = Node(tag: "section")
        let sibling = Node(tag: "aside")
        let target = Node(tag: "div", attributes: ["id": "anchor"])
        doc.append(html)
        html.append(body)
        body.append(section)
        body.append(sibling)
        section.append(target)

        let selector = try #require(ElementSelector(validating: ":target-within"))
        let sheet = StyleSheet(":target-within { color: red }", viewportWidth: 800)
        #expect(sheet.userActions.contains(.target))

        // No target yet.
        #expect(!selector.matches(target))
        #expect(!selector.matches(section))
        #expect(!selector.matches(body))

        // Set document targetElement -> target and all inclusive ancestors match; sibling does not.
        doc.targetElement = target
        #expect(selector.matches(target))
        #expect(selector.matches(section))
        #expect(selector.matches(body))
        #expect(selector.matches(html))
        #expect(!selector.matches(sibling))

        // Shadow DOM: target inside a shadow tree makes shadow wrapper and host match :target-within.
        let host = Node(tag: "div")
        body.append(host)
        let shadow = try #require(host.attachShadow(.init(mode: .open)))
        let shadowWrap = Node(tag: "div")
        let shadowTarget = Node(tag: "span", attributes: ["id": "deep"])
        shadow.append(shadowWrap)
        shadowWrap.append(shadowTarget)

        doc.targetElement = shadowTarget
        #expect(selector.matches(shadowTarget))
        #expect(selector.matches(shadowWrap))
        #expect(selector.matches(host))
        #expect(selector.matches(body))
        #expect(!selector.matches(section))
        #expect(StyleSheet.supports("selector(:target-within)"))
    }

    @Test(
        ":heading and :heading(<An+B>#) match HTML h1-h6, serialize canonically, and reject invalid arguments"
    )
    func headingAndFunctionalHeadingSelectors() throws {
        let doc = Node(tag: "#document")
        let html = Node(tag: "html")
        let body = Node(tag: "body")
        doc.append(html)
        html.append(body)

        let headings = (1...6).map { level -> Node in
            let el = Node(tag: "h\(level)")
            body.append(el)
            return el
        }
        let div = Node(tag: "div")
        let h7 = Node(tag: "h7")
        let svgH1 = Node(tag: "h1", namespace: .svg)
        body.append(div)
        body.append(h7)
        body.append(svgH1)

        // :heading matches h1-h6 in HTML namespace only.
        let anyHeading = try #require(ElementSelector(validating: ":heading"))
        for heading in headings {
            #expect(anyHeading.matches(heading), "\(heading.tag)")
        }
        #expect(!anyHeading.matches(div))
        #expect(!anyHeading.matches(h7))
        #expect(!anyHeading.matches(svgH1))

        // :heading(<An+B>#) matches exact levels, odd/even, and comma-separated lists.
        let oddHeading = try #require(ElementSelector(validating: ":heading(odd)"))
        #expect(headings.filter { oddHeading.matches($0) }.map(\.tag) == ["h1", "h3", "h5"])

        let evenHeading = try #require(ElementSelector(validating: ":heading(2n)"))
        #expect(headings.filter { evenHeading.matches($0) }.map(\.tag) == ["h2", "h4", "h6"])

        let topThree = try #require(ElementSelector(validating: ":heading(-n+3)"))
        #expect(headings.filter { topThree.matches($0) }.map(\.tag) == ["h1", "h2", "h3"])

        let multi = try #require(ElementSelector(validating: ":heading(1, 4, 6)"))
        #expect(headings.filter { multi.matches($0) }.map(\.tag) == ["h1", "h4", "h6"])

        // Syntactically valid out-of-range An+B parses cleanly and matches nothing.
        let outOfRange = try #require(ElementSelector(validating: ":heading(7)"))
        #expect(headings.allSatisfy { !outOfRange.matches($0) })

        // Canonical serialization & CSS.supports("selector(...)").
        #expect(ElementSelector.serialized(":HEADING") == ":heading")
        #expect(ElementSelector.serialized(":HEADING( odd )") == ":heading(2n+1)")
        #expect(ElementSelector.serialized(":heading( 2n , 5 )") == ":heading(2n, 5)")
        #expect(StyleSheet.supports("selector(:heading)"))
        #expect(StyleSheet.supports("selector(:heading(2n+1))"))
        #expect(StyleSheet.supports("selector(:heading(1, 3, 5))"))

        // Invalid arguments are rejected.
        for invalid in [
            ":heading()",
            ":heading(   )",
            ":heading(1,)",
            ":heading(,1)",
            ":heading(1,,2)",
            ":heading(foo)",
            ":heading(1 2)",
            ":heading(2n+1 of .title)",
        ] {
            #expect(ElementSelector(validating: invalid) == nil, "\(invalid)")
            #expect(ElementSelector.serialized(invalid) == nil, "\(invalid)")
            #expect(!StyleSheet.supports("selector(\(invalid))"), "\(invalid)")
        }
    }
}
