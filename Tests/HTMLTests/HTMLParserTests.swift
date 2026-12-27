import DOM
import HTML
import Testing

@Suite("HTML parsing")
struct HTMLParserTests {
    @Test("builds the document, head, body and lowercased attributes")
    func buildsDocumentStructure() throws {
        let document = HTMLParser.parse(
            "<!doctype html><HTML lang=EN><head><title>A &amp; B</title></head><body><main ID=app>Hello <strong>world</strong></main></body></HTML>"
        )

        #expect(document.tag == "#document")
        #expect(document.children.map(\.tag) == ["#doctype", "html"])
        let html = try #require(document.firstElementChild)
        #expect(html.tag == "html")
        #expect(html["LANG"] == "EN")
        #expect(html.children.map(\.tag) == ["head", "body"])
        #expect(html.children[0].textContent == "A & B")
        #expect(html.children[1].children[0].tag == "main")
        #expect(html.children[1].children[0]["id"] == "app")
        #expect(html.children[1].textContent == "Hello world")
    }

    @Test("leading HTML spaces leave metadata in the head and body start tags supply missing attributes")
    func impliedSections() throws {
        let document = HTMLParser.parse(
            "<!doctype html>\n<html>\t<title>x</title> y<body id=a><body id=b lang=en>"
        )
        let html = try #require(document.firstElementChild)
        #expect(html.children.map(\.tag) == ["head", "body"])
        let head = try #require(html.children.first)
        #expect(head.children.first?.tag == "title")
        #expect(head.textContent == "x ")
        let body = try #require(html.children.last)
        #expect(body.textContent == "y")
        #expect(body.attributes == ["id": "a", "lang": "en"])
        let text = HTMLParser.parse(" \n&nbsp;z")
        #expect(text.descendants.first { $0.tag == "body" }?.textContent == "\u{a0}z")
    }

    @Test func onlyTheInitialDoctypeDeterminesTheDocumentMode() throws {
        let document = HTMLParser.parse(
            " <!--before--><!DoCtYpE HTML PUBLIC 'sample' 'system'><!doctype other>"
        )
        let type = try #require(document.children.first { $0.tag == "#doctype" })
        #expect(document.children.map(\.tag) == ["#comment", "#doctype", "html"])
        #expect(type.data == "html")
        #expect(type.doctypeIdentifiers?.publicID == "sample")
        #expect(type.doctypeIdentifiers?.systemID == "system")
        #expect(document.remove(type))
        #expect(!document.quirksMode)
        let late = HTMLParser.parse("<p>text<!doctype html>")
        #expect(late.quirksMode)
        #expect(!late.descendants.contains { $0.tag == "#doctype" })
        #expect(HTMLParser.parse("<!doctype other>").quirksMode)
        #expect(HTMLParser.parse("<!doctype html SYSTEM>").quirksMode)
    }

    @Test func inertParsingKeepsMarkupAfterIgnoredEndTags() {
        let markup = String(repeating: "</i>", count: 65_537) + "<b>end</b>"
        let fragment = HTMLParser.parseInert(markup, fragmentContext: Node(tag: "div"))
        #expect(fragment.firstElementChild?.textContent == "end")
    }

    @Test("template parsing cannot close surrounding elements or start a body")
    func templateInsertionScope() throws {
        let document = HTMLParser.parse(
            """
            <head><template><div>inert</div><body id=bad></template><title>next</title></head>
            <body id=ok><p><template></p><div>inside</div></template>after</p>
            """
        )
        let head = try #require(document.descendants.first { $0.tag == "head" })
        let body = try #require(document.descendants.first { $0.tag == "body" })
        #expect(head.elementChildren.map(\.tag) == ["template", "title"])
        #expect(head.textContent == "next")
        #expect(body["id"] == "ok")
        #expect(body.firstElementChild?.textContent == "after")
        #expect(document.descendants.allSatisfy { $0.tag != "div" })
    }

    @Test("decodes named and numeric character references")
    func decodesCharacterReferences() throws {
        let document = HTMLParser.parse(
            "<p title='&quot; &copy; &#x1F642;'>A&nbsp;B &#169; &#x1f642; &NotEqualTilde;</p>"
        )
        let paragraph = try #require(document.descendants.first(where: { $0.tag == "p" }))

        #expect(paragraph["title"] == "\" © 🙂")
        #expect(paragraph.textContent == "A B © 🙂 ≂̸")
    }

    @Test("preserves script data and decodes RCDATA")
    func handlesRawTextAndRCDATA() throws {
        let document = HTMLParser.parse(
            "<title>a &amp; b</title><script>const x = '&amp;';</script><textarea>&lt;ok&gt;</textarea>"
        )

        let title = try #require(document.descendants.first(where: { $0.tag == "title" }))
        let script = try #require(document.descendants.first(where: { $0.tag == "script" }))
        let textarea = try #require(document.descendants.first(where: { $0.tag == "textarea" }))
        #expect(title.textContent == "a & b")
        #expect(script.textContent == "const x = '&amp;';")
        #expect(textarea.textContent == "<ok>")
    }

    @Test(
        "ignores a line break directly after a pre, listing or textarea start tag",
        arguments: [
            ("<textarea>\n</textarea>", ""), ("<textarea>\r\n\nx</textarea>", "\nx"),
            ("<listing>&#10;x</listing>", "x"), ("<pre>\n<b>x</b>\n</pre>", "x\n"),
            ("<pre><b></b>\nx</pre>", "\nx"), ("<div>\nx</div>", "\nx"), ("<xmp>\nx</xmp>", "\nx"),
        ]
    )
    func ignoresLeadingLineBreak(markup: String, text: String) {
        #expect(HTMLParser.parse("<body>" + markup).textContent == text)
        #expect(HTMLParser.parseInert(markup, fragmentContext: Node(tag: "div")).textContent == text)
    }

    @Test("matches raw-text end tags using ASCII case-insensitivity")
    func matchesRawTextEndTagsUsingASCIICaseInsensitivity() throws {
        let document = HTMLParser.parse("<script>one</sKript>two</script>")
        let script = try #require(document.descendants.first(where: { $0.tag == "script" }))

        #expect(script.textContent == "one</sKript>two")
    }

    @Test("repairs common omitted closing tags and preserves void elements")
    func repairsCommonMarkup() throws {
        let document = HTMLParser.parse("<ul><li>one<li>two</ul><p>alpha<p>beta<img src=a>tail")
        let listItems = document.descendants.filter { $0.tag == "li" }
        let paragraphs = document.descendants.filter { $0.tag == "p" }
        let image = try #require(document.descendants.first(where: { $0.tag == "img" }))

        #expect(listItems.map(\.textContent) == ["one", "two"])
        #expect(paragraphs.map(\.textContent) == ["alpha", "betatail"])
        #expect(image.children.isEmpty)
        #expect(image.parent?.tag == "p")
    }

    @Test("retains comments but excludes them from ancestor text content")
    func excludesCommentsFromAncestorText() throws {
        let document = HTMLParser.parse("<div>before<!-- hidden -->after</div>")
        let division = try #require(document.descendants.first(where: { $0.tag == "div" }))
        let comment = try #require(division.children.first(where: { $0.tag == "#comment" }))

        #expect(comment.data == " hidden ")
        #expect(comment.textContent == " hidden ")
        #expect(division.textContent == "beforeafter")
    }

    @Test("node ownership, text replacement and cycle prevention remain finite")
    func managesNodeOwnership() {
        let parent = Node(tag: "div")
        let child = Node(tag: "span")
        let otherParent = Node(tag: "section")
        parent.append(child)
        otherParent.append(child)
        child.append(otherParent)

        #expect(parent.children.isEmpty)
        #expect(otherParent.children.count == 1)
        #expect(otherParent.children.first === child)
        #expect(child.children.isEmpty)
        otherParent.textContent = "replaced"
        #expect(otherParent.textContent == "replaced")
        #expect(otherParent.children.first?.parent === otherParent)
    }

    @Test("keeps deeply nested elements and inert template contents separate")
    func preservesNesting() {
        let source = String(repeating: "<div>", count: 3_000) + String(repeating: "</div>", count: 3_000)
        let document = HTMLParser.parse(source)
        var parent = document.descendants.first { $0.tag == "body" }
        for _ in 0..<3_000 { parent = parent?.firstElementChild }
        #expect(parent?.tag == "div")
        let retained = HTMLParser.parse("<section><p>word</p></section>").descendants.first {
            $0.tag == "section"
        }
        #expect(retained?.firstElementChild?.textContent == "word")
        let deep = HTMLParser.parse(
            String(repeating: "<div>", count: 150)
                + "<template><template></template><script>hidden</script></template>visible"
        )
        #expect(deep.textContent == "visible")
    }

    @Test("noscript parsing follows the scripting flag")
    func parsesNoScriptAccordingToScriptingFlag() throws {
        let source = "<head><noscript><b>fallback</b></noscript>"
        let scripting = HTMLParser.parse(source, scriptingEnabled: true)
        let noScripting = HTMLParser.parse(source, scriptingEnabled: false)
        let scriptingNoScript = try #require(scripting.descendants.first { $0.tag == "noscript" })
        let noScriptingNoScript = try #require(noScripting.descendants.first { $0.tag == "noscript" })

        #expect(scriptingNoScript.textContent == "<b>fallback</b>")
        #expect(!scriptingNoScript.descendants.contains { $0.tag == "b" })
        #expect(noScriptingNoScript.descendants.contains { $0.tag == "b" })
        #expect(noScriptingNoScript.textContent == "fallback")
    }

    @Test("foreign content enters SVG and returns to HTML for table cells")
    func switchesForeignContentNamespace() throws {
        let document = HTMLParser.parse("<table><tr><td><svg><desc><td>next")
        let svg = try #require(document.descendants.first { $0.tag == "svg" })
        let description = try #require(svg.children.first { $0.tag == "desc" })
        let cells = document.descendants.filter { $0.tag == "td" }

        #expect(svg.namespace == .svg)
        #expect(description.namespace == .svg)
        #expect(cells.count == 2)
        #expect(cells.allSatisfy { $0.namespace == .html })
        #expect(cells[1].textContent == "next")
    }

    @Test func svgElementsRegainTheirCapitalsAndCloseInAnyCase() throws {
        let document = HTMLParser.parse(
            "<svg><CLIPPATH><rect/></clipPath><lineargradient></LINEARGRADIENT><g></g></svg><clippath></clippath>"
        )
        let svg = try #require(document.descendants.first { $0.tag == "svg" })
        #expect(svg.children.map(\.tag) == ["clipPath", "linearGradient", "g"])
        #expect(document.descendants.contains { $0.tag == "clippath" && $0.namespace == .html })
    }

    @Test func contentMovedOutOfATableKeepsItsOwnChildren() throws {
        let document = HTMLParser.parse("<!doctype html><table>a<b>c</b><tr><td>d</td></tr></table>")
        let body = try #require(document.descendants.first { $0.tag == "body" })
        #expect(body.children.map(\.tag) == ["#text", "b", "table"])
        #expect(body.children[1].textContent == "c")
        #expect(body.textContent == "acd")
    }

    @Test(arguments: ["<col><col>", "<colgroup><col><col>", "<colgroup> <col><col></colgroup>"])
    func otherTagsEndAColumnGroup(columns: String) throws {
        let document = HTMLParser.parse("<!doctype html><table>\(columns)<tr><td>a</td></tr></table>")
        let table = try #require(document.descendants.first { $0.tag == "table" })
        #expect(table.children.map(\.tag) == ["colgroup", "tbody"])
        #expect(table.children[0].children.filter { $0.tag == "col" }.count == 2)
        #expect(table.children[1].textContent == "a")
    }

    @Test(arguments: ["<col>", "<colgroup></colgroup>", "<tbody>", "<tr>", "<td>"])
    func tablePartsEndACaption(part: String) throws {
        let document = HTMLParser.parse("<!doctype html><table><caption><i>a\(part)</table>")
        let table = try #require(document.descendants.first { $0.tag == "table" })
        #expect(table.children.count == 2)
        #expect(table.children[0].tag == "caption")
        #expect(table.children[0].textContent == "a")
    }

    @Test func textEndsAColumnGroupAndMovesOutOfTheTable() throws {
        let document = HTMLParser.parse("<!doctype html><table><colgroup><col>a<col></table>")
        let body = try #require(document.descendants.first { $0.tag == "body" })
        #expect(body.children.map(\.tag) == ["#text", "table"])
        #expect(body.children[1].children.map(\.tag) == ["colgroup", "colgroup"])
    }

    @Test func srcdocDocumentsNeverUseQuirksMode() {
        #expect(HTMLParser.parse("<p>a").quirksMode)
        #expect(!HTMLParser.parse("<p>a", isSrcdoc: true).quirksMode)
        #expect(!HTMLParser.parse("<!doctype other><p>a", isSrcdoc: true).quirksMode)
    }

    @Test("attaches declarative shadow roots with options and case-insensitive modes")
    func declarativeShadowRootModesAndOptions() throws {
        let document = HTMLParser.parse(
            """
            <!doctype html>
            <body>
              <div id=a><template shadowrootmode="OPEN" shadowrootdelegatesfocus shadowrootclonable shadowrootserializable shadowrootslotassignment="MANUAL"><span>one</span></template><b>light</b></div>
              <x-card id=b><template SHADOWROOTMODE="ClOsEd"><p>hidden</p></template></x-card>
              <p id=c><template shadowrootmode="open"><div>block</div></template>tail</p>
            </body>
            """
        )
        let hostA = try #require(document.descendants.first { $0["id"] == "a" })
        let shadowA = try #require(hostA.shadowRoot)
        let optionsA = try #require(shadowA.shadowOptions)
        #expect(optionsA.mode == .open)
        #expect(optionsA.delegatesFocus)
        #expect(optionsA.clonable)
        #expect(optionsA.serializable)
        #expect(optionsA.slotAssignment == .manual)
        #expect(optionsA.declarative)
        #expect(shadowA.documentFragmentHost === hostA)
        #expect(shadowA.ownerDocument === document)
        #expect(shadowA.elementChildren.map(\.tag) == ["span"])
        #expect(shadowA.textContent == "one")
        #expect(hostA.elementChildren.map(\.tag) == ["b"])

        let hostB = try #require(document.descendants.first { $0["id"] == "b" })
        let shadowB = try #require(hostB.shadowRoot)
        let optionsB = try #require(shadowB.shadowOptions)
        #expect(optionsB.mode == .closed)
        #expect(!optionsB.delegatesFocus)
        #expect(!optionsB.clonable)
        #expect(!optionsB.serializable)
        #expect(optionsB.slotAssignment == .named)
        #expect(shadowB.textContent == "hidden")
        #expect(hostB.children.isEmpty)

        let hostC = try #require(document.descendants.first { $0["id"] == "c" })
        let shadowC = try #require(hostC.shadowRoot)
        #expect(shadowC.elementChildren.map(\.tag) == ["div"])
        #expect(hostC.textContent == "tail")

        let bodyHost = HTMLParser.parse(
            "<body><template shadowrootmode=open><em>in body</em></template></body>"
        )
        let body = try #require(bodyHost.descendants.first { $0.tag == "body" })
        #expect(body.shadowRoot?.textContent == "in body")
        #expect(body.children.isEmpty)
    }

    @Test("leaves invalid, duplicate, disabled, and top-level fragment templates in light DOM")
    func declarativeShadowRootFallbacksAndBoundaries() throws {
        let document = HTMLParser.parse(
            """
            <!doctype html>
            <template shadowrootmode="open"><i>in head</i></template>
            <body>
              <div id=dup><template shadowrootmode="open"><span>first</span></template><template shadowrootmode="closed"><span>second</span></template></div>
              <div id=badmode><template shadowrootmode="invalid"><span>kept</span></template><template shadowrootmode="open"><span>attached</span></template></div>
              <button id=btn><template shadowrootmode="open"><span>nope</span></template></button>
              <a id=link><template shadowrootmode="open"><span>nope</span></template></a>
              <font-face id=disallowed><template shadowrootmode="open"><span>nope</span></template></font-face>
              <svg><foreignObject id=fo><template shadowrootmode="open"><span>nope</span></template></foreignObject></svg>
              <div id=scope><template shadowrootmode="open"></div><span>still shadow</span></template><b id=after>light</b></div>
              <div id=unclosed><template shadowrootmode="open"><em>eof
            """
        )
        let head = try #require(document.descendants.first { $0.tag == "head" })
        #expect(head.shadowRoot == nil)
        #expect(head.elementChildren.map(\.tag) == ["template"])

        let dup = try #require(document.descendants.first { $0["id"] == "dup" })
        #expect(dup.shadowRoot?.textContent == "first")
        #expect(dup.elementChildren.map(\.tag) == ["template"])
        #expect(dup.firstElementChild?.templateContents?.textContent == "second")

        let badmode = try #require(document.descendants.first { $0["id"] == "badmode" })
        #expect(badmode.shadowRoot?.textContent == "attached")
        #expect(badmode.elementChildren.map(\.tag) == ["template"])
        #expect(badmode.firstElementChild?.templateContents?.textContent == "kept")

        for id in ["btn", "link", "disallowed", "fo"] {
            let host = try #require(document.descendants.first { $0["id"] == id })
            #expect(host.shadowRoot == nil, "host \(id) must not attach shadow root")
            #expect(host.elementChildren.map(\.tag) == ["template"])
            #expect(host.firstElementChild?.templateContents?.textContent == "nope")
        }

        let scoped = try #require(document.descendants.first { $0["id"] == "scope" })
        #expect(scoped.shadowRoot?.textContent == "still shadow")
        #expect(scoped.elementChildren.map(\.tag) == ["b"])

        let unclosed = try #require(document.descendants.first { $0["id"] == "unclosed" })
        #expect(unclosed.shadowRoot?.textContent == "eof")
        #expect(unclosed.children.isEmpty)

        let disabled = HTMLParser.parse(
            "<div><template shadowrootmode=open><span>off</span></template></div>",
            allowDeclarativeShadowRoots: false
        )
        let disabledHost = try #require(disabled.descendants.first { $0.tag == "div" })
        #expect(disabledHost.shadowRoot == nil)
        #expect(disabledHost.elementChildren.map(\.tag) == ["template"])

        let context = Node(tag: "div")
        let inertDefault = HTMLParser.parseInert(
            "<section><template shadowrootmode=open><span>no</span></template></section>",
            fragmentContext: context
        )
        #expect(inertDefault.firstElementChild?.shadowRoot == nil)
        #expect(inertDefault.firstElementChild?.firstElementChild?.tag == "template")

        let unsafeFragment = HTMLParser.parseInert(
            "<template shadowrootmode=open><span>top</span></template><section><template shadowrootmode=open><span>nested</span></template></section>",
            fragmentContext: context,
            allowDeclarativeShadowRoots: true
        )
        #expect(context.shadowRoot == nil)
        #expect(unsafeFragment.elementChildren.map(\.tag) == ["template", "section"])
        #expect(unsafeFragment.elementChildren[0].templateContents?.textContent == "top")
        #expect(unsafeFragment.elementChildren[1].shadowRoot?.textContent == "nested")
    }

    @Test("supports nested declarative shadow hosts, inert templates, and slot assignment")
    func nestedDeclarativeShadowRootsAndSlots() throws {
        let document = HTMLParser.parse(
            """
            <div id=outer>
              <span slot=lead>before</span>
              <template shadowrootmode=open>
                <slot name=lead></slot>
                <section id=inner>
                  <template shadowrootmode=closed>
                    <slot></slot>
                  </template>
                  <em>projected</em>
                </section>
                <template id=inert><b>inert</b></template>
                <slot></slot>
              </template>
              <span id=def>after</span>
            </div>
            <template id=holder>
              <div id=inside-template><template shadowrootmode=open><u>nested in template</u></template></div>
            </template>
            """
        )
        let outer = try #require(document.descendants.first { $0["id"] == "outer" })
        let outerShadow = try #require(outer.shadowRoot)
        let slots = outerShadow.descendants.filter { $0.tag == "slot" }
        #expect(slots.count == 2)
        #expect(slots[0].assignedNodes().map(\.textContent) == ["before"])
        #expect(slots[1].assignedNodes().contains { $0["id"] == "def" })

        let inner = try #require(outerShadow.descendants.first { $0["id"] == "inner" })
        let innerShadow = try #require(inner.shadowRoot)
        #expect(innerShadow.shadowOptions?.mode == .closed)
        let innerSlot = try #require(innerShadow.descendants.first { $0.tag == "slot" })
        #expect(innerSlot.assignedNodes().contains { $0.tag == "em" })

        let inert = try #require(outerShadow.descendants.first { $0["id"] == "inert" })
        #expect(inert.templateContents?.textContent == "inert")

        let holder = try #require(document.descendants.first { $0["id"] == "holder" })
        let insideTemplate = try #require(
            holder.templateContents?.descendants.first { $0["id"] == "inside-template" }
        )
        #expect(insideTemplate.shadowRoot?.textContent == "nested in template")
        #expect(insideTemplate.shadowRoot?.ownerDocument === holder.templateContents?.ownerDocument)
        #expect(insideTemplate.shadowRoot?.ownerDocument !== document)
    }
}

@Test func nestedTableScope() throws {
    let doc = HTMLParser.parse(
        "<table><tr><td><table><tr><td>x</td></tr></table></td><td>y</td></tr></table>"
    )
    let tables = doc.descendants.filter { $0.tag == "table" }
    #expect(tables.count == 2)
    let inner = try #require(tables.last)
    #expect(inner.parent?.tag == "td")
    #expect(inner.parent?.parent?.children.count == 2)
    #expect(inner.parent?.parent?.parent?.tag == "tbody")
    #expect(tables.first?.textContent == "xy")
}

@Test func sourceLocationsTrackCRLFAndUTF16Columns() throws {
    let doc = HTMLParser.parse("a\r\nb\rc\n🙂é€<script>1</script>\r\n<style>p{}</style>")
    let script = try #require(doc.descendants.first { $0.tag == "script" })
    let style = try #require(doc.descendants.first { $0.tag == "style" })
    // Line 1: "a\r\n", Line 2: "b\r", Line 3: "c\n", Line 4: "🙂"(2) + "é"(1) + "€"(1) + "<script>"(8) -> col 13
    #expect(script.sourceStart?.line == 4)
    #expect(script.sourceStart?.column == 13)
    // Line 5: "<style>"(7) -> col 8
    #expect(style.sourceStart?.line == 5)
    #expect(style.sourceStart?.column == 8)
}

@Test func lineBreaksInInputBecomeLineFeeds() throws {
    let markup = "<p title='a\r\nb\rc'>x\r\n\ry&#13;z</p><!--1\r2-->"
    let parsed = HTMLParser.parse("<body>" + markup)
    let fragment = HTMLParser.parseInert(markup, fragmentContext: Node(tag: "div"))
    for root in [parsed, fragment] {
        let p = try #require(root.descendants.first { $0.tag == "p" })
        #expect(p["title"] == "a\nb\nc")
        #expect(p.textContent == "x\n\ny\rz")
        #expect(root.descendants.first { $0.tag == "#comment" }?.data == "1\n2")
    }
}

@Test func decodesWindows1252AndLiteralAmpersands() throws {
    let doc = HTMLParser.parse(
        "<p data-q='a&copy=1&copy;=2'>x & y &#128; &#x99; &#0; &#xD800; &#999999999999999999999; &amp; z</p>"
    )
    let p = try #require(doc.descendants.first { $0.tag == "p" })
    #expect(p["data-q"] == "a&copy=1©=2")
    #expect(p.textContent == "x & y € ™ \u{FFFD} \u{FFFD} \u{FFFD} & z")
}

@Test func unclosedTableInTemplateDoesNotLeakTableContext() throws {
    let doc = HTMLParser.parse("<template><table></template><b>outside</b>")
    let bold = try #require(doc.descendants.first { $0.tag == "b" })
    #expect(bold.parent?.tag == "body")
    #expect(bold.textContent == "outside")
}

@Test func framesetAfterHeadAndSiblingFrames() throws {
    let doc = HTMLParser.parse(
        "<head><title>T</title></head><frameset cols='50%,50%'><frame src='a.html'><frame src='b.html'></frameset>"
    )
    let html = try #require(doc.firstElementChild)
    #expect(html.children.filter(\.isElement).map(\.tag) == ["head", "frameset"])
    #expect(doc.descendants.first { $0.tag == "body" } == nil)
    let frameset = try #require(html.children.first { $0.tag == "frameset" })
    #expect(frameset["cols"] == "50%,50%")
    let frames = frameset.children.filter(\.isElement)
    #expect(frames.map(\.tag) == ["frame", "frame"])
    #expect(frames.compactMap { $0["src"] } == ["a.html", "b.html"])
}

@Test func framesetReplacesEmptyBodyOnlyWhenFramesetOk() throws {
    let replaced = HTMLParser.parse("<body>   <!-- c --><frameset><frame src='a.html'></frameset>")
    let replacedHTML = try #require(replaced.firstElementChild)
    #expect(replacedHTML.children.filter(\.isElement).map(\.tag) == ["head", "frameset"])

    let afterElement = HTMLParser.parse("<body><p>hi</p><frameset><frame src='a.html'></frameset>")
    let afterElementHTML = try #require(afterElement.firstElementChild)
    #expect(afterElementHTML.children.filter(\.isElement).map(\.tag) == ["head", "body"])
    #expect(afterElement.descendants.first { $0.tag == "frameset" } == nil)

    let afterText = HTMLParser.parse("<body>text<frameset><frame src='a.html'></frameset>")
    let afterTextHTML = try #require(afterText.firstElementChild)
    #expect(afterTextHTML.children.filter(\.isElement).map(\.tag) == ["head", "body"])
    #expect(afterText.descendants.first { $0.tag == "frameset" } == nil)
}

@Test func nestedFramesetNoframesRawtextAndIgnoredTokens() throws {
    let doc = HTMLParser.parse(
        """
        <frameset rows='*,*'>
          <div>ignored</div>stray
          <frameset cols='*,*'>
            <frame src='a.html'>
            <frame src='b.html'>
          </frameset>
          <noframes><p>fallback</p></noframes>
          <frame src='c.html'>
        </frameset>
        <noframes><b>after</b></noframes>
        <p>ignored-after</p>
        """
    )
    let html = try #require(doc.firstElementChild)
    #expect(html.children.filter(\.isElement).map(\.tag) == ["head", "frameset", "noframes"])
    let outer = try #require(html.children.first { $0.tag == "frameset" })
    #expect(outer.children.filter(\.isElement).map(\.tag) == ["frameset", "noframes", "frame"])
    let inner = try #require(outer.children.first { $0.tag == "frameset" })
    #expect(inner.children.filter(\.isElement).map(\.tag) == ["frame", "frame"])
    let innerNoframes = try #require(outer.children.first { $0.tag == "noframes" })
    #expect(innerNoframes.children.count == 1)
    #expect(innerNoframes.children[0].tag == "#text")
    #expect(innerNoframes.textContent == "<p>fallback</p>")
    let afterNoframes = try #require(html.children.first { $0.tag == "noframes" })
    #expect(afterNoframes.textContent == "<b>after</b>")
    #expect(doc.descendants.first { $0.tag == "div" } == nil)
    #expect(doc.descendants.first { $0.tag == "p" } == nil)
    #expect(!outer.textContent.contains("stray"))
}

@Test func framesetFragmentParsesSiblingFrames() throws {
    let fragment = HTMLParser.parseInert(
        "<frame src='a.html'><frame src='b.html'>",
        fragmentContext: Node(tag: "frameset")
    )
    #expect(fragment.children.filter(\.isElement).map(\.tag) == ["frame", "frame"])
}
