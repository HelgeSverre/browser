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

    @Test func inertParsingChargesImplicitAndTemplateNodesAcrossCalls() {
        var remaining = 10
        #expect(HTMLParser.parseInert("<template><p></template>", remainingNodes: &remaining) != nil)
        #expect(HTMLParser.parseInert("", remainingNodes: &remaining) == nil)
        let context = Node(tag: "div")
        #expect(
            HTMLParser.parseInert("<i/>text", fragmentContext: context, remainingNodes: &remaining)?
                .firstElementChild?.textContent == "text"
        )
        #expect(
            HTMLParser.parseInert("<template>", fragmentContext: context, remainingNodes: &remaining) == nil
        )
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

    @Test("caps pathological nesting while retaining a finite tree")
    func capsPathologicalNesting() {
        let source = String(repeating: "<div>", count: 3_000) + String(repeating: "</div>", count: 3_000)
        let document = HTMLParser.parse(source)
        var greatestDepth = 0
        var pending: [(Node, Int)] = [(document, 1)]

        while let (node, depth) = pending.popLast() {
            greatestDepth = max(greatestDepth, depth)
            pending.append(contentsOf: node.children.map { ($0, depth + 1) })
        }

        #expect(greatestDepth <= 128)
        #expect(document.descendants.count == 3_003)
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
