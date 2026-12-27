import Automation
import CSS
import DOM
import Foundation
import HTML
import Networking
import Testing

@testable import Web

@Suite("Accessibility tree builder")
struct AccessibilityTreeTests {
    private func parseAndBuild(
        _ html: String,
        frameId: String = "frame-1",
        registry: NodeRegistry = NodeRegistry(),
        computedStyle: ((Node) -> ComputedStyle)? = nil,
        focusedNode: Node? = nil,
        maxDepth: Int? = nil
    ) -> (document: Node, registry: NodeRegistry, tree: [AutomationAXNode]) {
        let document = HTMLParser.parse(html)
        let tree = AccessibilityTreeBuilder.buildFullTree(
            document: document,
            frameId: frameId,
            registry: registry,
            computedStyle: computedStyle,
            focusedNode: focusedNode,
            maxDepth: maxDepth
        )
        return (document, registry, tree)
    }

    private func property(_ name: String, on node: AutomationAXNode) -> AutomationAXProperty? {
        node.properties.first { $0.name == name }
    }

    private func findElement(in root: Node, matching predicate: (Node) -> Bool) -> Node? {
        if predicate(root) { return root }
        for child in root.children {
            if let found = findElement(in: child, matching: predicate) { return found }
        }
        return nil
    }

    // MARK: - Landmarks & Headings

    @Test func resolvesLandmarksAndScopingRules() throws {
        let (_, _, tree) = parseAndBuild(
            """
            <!doctype html>
            <html><body>
              <header>Site Header</header>
              <nav aria-label="Primary"><a href="https://example.org/home">Home</a></nav>
              <main>
                <header>Main Header</header>
                <article>
                  <footer>Article Footer</footer>
                </article>
                <section aria-label="Updates">News</section>
                <section>Unnamed section</section>
                <form aria-label="Subscribe"><button>Join</button></form>
                <form><button>Submit</button></form>
              </main>
              <aside>Related</aside>
              <search>Search area</search>
              <footer>Site Footer</footer>
            </body></html>
            """
        )

        let roles = tree.filter { !$0.ignored }.map(\.role)
        #expect(roles.contains("RootWebArea"))
        #expect(roles.contains("banner"))
        #expect(roles.contains("navigation"))
        #expect(roles.contains("main"))
        #expect(roles.contains("article"))
        #expect(roles.contains("complementary"))
        #expect(roles.contains("search"))
        #expect(roles.contains("contentinfo"))

        // Only top-level header/footer are banner/contentinfo; scoped ones become generic.
        #expect(tree.filter { !$0.ignored && $0.role == "banner" }.count == 1)
        #expect(tree.filter { !$0.ignored && $0.role == "contentinfo" }.count == 1)

        // Named section/form expose region/form; unnamed fall back to generic.
        let regions = tree.filter { !$0.ignored && $0.role == "region" }
        #expect(regions.count == 1)
        #expect(regions.first?.name == "Updates")

        let forms = tree.filter { !$0.ignored && $0.role == "form" }
        #expect(forms.count == 1)
        #expect(forms.first?.name == "Subscribe")

        // Navigation carries its aria-label.
        let nav = try #require(tree.first { $0.role == "navigation" })
        #expect(nav.name == "Primary")
        #expect(nav.nameSource == "attribute")
    }

    @Test func resolvesHeadingsWithLevelsAndLinksWithURL() throws {
        let (document, registry, tree) = parseAndBuild(
            """
            <!doctype html>
            <html>
              <head><title>Sample Page</title></head>
              <body>
                <h1>Main Title</h1>
                <h3>Subsection</h3>
                <div role="heading" aria-level="5">Custom Heading</div>
                <a href="https://example.org/docs">Documentation</a>
                <a>Plain Anchor</a>
                <img src="banner.png" alt="Site Banner">
                <img src="spacer.png" alt="">
              </body>
            </html>
            """
        )
        defer { _ = document }

        let root = try #require(tree.first { $0.role == "RootWebArea" })
        #expect(root.name == "Sample Page")
        #expect(root.frameId == "frame-1")

        let headings = tree.filter { !$0.ignored && $0.role == "heading" }
        #expect(headings.count == 3)
        #expect(headings[0].name == "Main Title")
        #expect(property("level", on: headings[0])?.value == .int(1))
        #expect(headings[1].name == "Subsection")
        #expect(property("level", on: headings[1])?.value == .int(3))
        #expect(headings[2].name == "Custom Heading")
        #expect(property("level", on: headings[2])?.value == .int(5))

        let links = tree.filter { !$0.ignored && $0.role == "link" }
        #expect(links.count == 1)
        #expect(links[0].name == "Documentation")
        #expect(property("url", on: links[0])?.value == .string("https://example.org/docs"))
        let backendID = try #require(links[0].backendDOMNodeId)
        #expect(registry.node(for: backendID)?.tag == "a")

        // Anchor without href maps to generic.
        let plainAnchor = try #require(
            tree.first { node in
                guard let id = node.backendDOMNodeId, let dom = registry.node(for: id) else { return false }
                return dom.tag == "a" && dom["href"] == nil
            }
        )
        #expect(plainAnchor.role == "generic")

        // Non-empty alt exposes image; empty alt is ignored.
        let images = tree.filter { !$0.ignored && $0.role == "image" }
        #expect(images.count == 1)
        #expect(images[0].name == "Site Banner")

        let ignoredEmptyAlt = try #require(
            tree.first { node in
                guard let id = node.backendDOMNodeId, let dom = registry.node(for: id) else { return false }
                return dom.tag == "img" && dom["alt"] == ""
            }
        )
        #expect(ignoredEmptyAlt.ignored)
    }

    // MARK: - Labels & AccName 1.2

    @Test func computesNamesFromLabelsAriaAndNativeElements() throws {
        let (_, _, tree) = parseAndBuild(
            """
            <!doctype html>
            <html><body>
              <label for="email">Email Address</label>
              <input id="email" type="email" placeholder="name@example.org" value="user@example.org">

              <label>Accept terms <input type="checkbox" checked></label>

              <span id="prefix" hidden>Billing</span>
              <span id="suffix">Address</span>
              <input id="addr" type="text" aria-labelledby="prefix suffix" aria-label="Fallback">

              <input type="text" placeholder="Search items" title="Search box">
              <input type="text" title="Account code">

              <fieldset>
                <legend>Preferences</legend>
                <input type="radio" name="plan" value="a" aria-label="Plan A">
              </fieldset>

              <table>
                <caption>Quarterly Totals</caption>
                <thead><tr><th scope="col">Quarter</th><th scope="row">Total</th></tr></thead>
                <tbody><tr><td>Q1</td><td>42</td></tr></tbody>
              </table>

              <figure>
                <img src="chart.png" alt="Chart">
                <figcaption>Annual Growth</figcaption>
              </figure>
            </body></html>
            """
        )

        let textboxNodes = tree.filter { !$0.ignored && $0.role == "textbox" }
        let email = try #require(textboxNodes.first { $0.name == "Email Address" })
        #expect(email.nameSource == "relatedElement")
        #expect(email.value == "user@example.org")

        let checkbox = try #require(tree.first { !$0.ignored && $0.role == "checkbox" })
        #expect(checkbox.name == "Accept terms")
        #expect(property("checked", on: checkbox)?.value == .string("true"))

        // aria-labelledby wins over aria-label and includes hidden referenced elements.
        let addr = try #require(textboxNodes.first { $0.name == "Billing Address" })
        #expect(addr.nameSource == "relatedElement")

        // Placeholder fallback when no label or ARIA name exists.
        let placeholderField = try #require(textboxNodes.first { $0.name == "Search items" })
        #expect(placeholderField.nameSource == "placeholder")
        #expect(placeholderField.description == "Search box")

        // Title fallback consumes title so description stays nil.
        let titleField = try #require(textboxNodes.first { $0.name == "Account code" })
        #expect(titleField.nameSource == "attribute")
        #expect(titleField.description == nil)

        let fieldset = try #require(tree.first { !$0.ignored && $0.role == "group" })
        #expect(fieldset.name == "Preferences")

        let table = try #require(tree.first { !$0.ignored && $0.role == "table" })
        #expect(table.name == "Quarterly Totals")
        #expect(tree.contains { !$0.ignored && $0.role == "columnheader" && $0.name == "Quarter" })
        #expect(tree.contains { !$0.ignored && $0.role == "rowheader" && $0.name == "Total" })
        #expect(tree.contains { !$0.ignored && $0.role == "cell" && $0.name == "42" })

        let figure = try #require(tree.first { !$0.ignored && $0.role == "figure" })
        #expect(figure.name == "Annual Growth")
    }

    @Test func preventsCyclesInAriaLabelledByAndComputesDescriptions() throws {
        let (_, _, tree) = parseAndBuild(
            """
            <!doctype html>
            <html><body>
              <div id="a" role="button" aria-labelledby="b">Alpha</div>
              <div id="b" role="button" aria-labelledby="a">Beta</div>
              <button id="self" aria-labelledby="self" aria-label="Self Label">Ignored</button>
              <span id="help" hidden>Must be at least 8 characters</span>
              <input type="text" aria-label="Username" aria-describedby="help">
              <input type="text" aria-label="Nickname" aria-description="Optional alias">
            </body></html>
            """
        )

        let buttons = tree.filter { !$0.ignored && $0.role == "button" }
        #expect(buttons.count == 3)
        #expect(buttons.first { $0.name == "Self Label" } != nil)

        let username = try #require(tree.first { $0.role == "textbox" && $0.name == "Username" })
        #expect(username.description == "Must be at least 8 characters")

        let nickname = try #require(tree.first { $0.role == "textbox" && $0.name == "Nickname" })
        #expect(nickname.description == "Optional alias")
    }

    // MARK: - Hidden, Ignored & Presentation Lifting

    @Test func respectsHiddenInertAriaHiddenAndComputedStyles() throws {
        let document = HTMLParser.parse(
            """
            <!doctype html>
            <html><body>
              <script>var x = 1;</script>
              <div hidden><button>Hidden Attr</button></div>
              <div inert><button>Inert Attr</button></div>
              <div aria-hidden="true"><button aria-hidden="false">Aria Hidden</button></div>
              <input type="hidden" value="secret">
              <div id="css-none"><button>Display None</button></div>
              <div id="css-vis"><button id="css-vis-child">Restored Visible</button></div>
              <pre>  spaced  </pre>
              <div>   </div>
              <button>Visible</button>
            </body></html>
            """
        )
        let registry = NodeRegistry()
        let tree = AccessibilityTreeBuilder.buildFullTree(
            document: document,
            frameId: "frame-1",
            registry: registry,
            computedStyle: { node in
                switch node["id"] {
                case "css-none": ["display": "none"]
                case "css-vis": ["visibility": "hidden"]
                case "css-vis-child": ["visibility": "visible"]
                default: [:]
                }
            }
        )

        let visibleButtons = tree.filter { !$0.ignored && $0.role == "button" }.compactMap(\.name)
        #expect(visibleButtons == ["Restored Visible", "Visible"])

        let hiddenInput = try #require(
            tree.first { node in
                guard let id = node.backendDOMNodeId, let dom = registry.node(for: id) else { return false }
                return dom.tag == "input"
            }
        )
        #expect(hiddenInput.ignored)

        let staticTexts = tree.filter { !$0.ignored && $0.role == "StaticText" }.compactMap(\.name)
        #expect(staticTexts.contains("  spaced  "))
        #expect(!staticTexts.contains("   "))
    }

    @Test func presentationLiftsChildrenUnlessConflicting() throws {
        let (_, _, tree) = parseAndBuild(
            """
            <!doctype html>
            <html><body>
              <main>
                <div role="presentation">
                  <button>Lifted</button>
                </div>
                <button role="presentation">Still Button</button>
                <div role="none" aria-label="Named Generic">Inside</div>
              </main>
            </body></html>
            """
        )

        let main = try #require(tree.first { !$0.ignored && $0.role == "main" })
        let liftedButton = try #require(
            tree.first { !$0.ignored && $0.role == "button" && $0.name == "Lifted" }
        )
        let stillButton = try #require(
            tree.first { !$0.ignored && $0.role == "button" && $0.name == "Still Button" }
        )
        let namedGeneric = try #require(
            tree.first { !$0.ignored && $0.role == "generic" && $0.name == "Named Generic" }
        )

        #expect(main.childIds.contains(liftedButton.nodeId))
        #expect(liftedButton.parentId == main.nodeId)
        #expect(main.childIds.contains(stillButton.nodeId))
        #expect(main.childIds.contains(namedGeneric.nodeId))

        let presentationDiv = try #require(tree.first { $0.role == "presentation" })
        #expect(presentationDiv.ignored)
        #expect(presentationDiv.ignoredReasons.contains { $0.name == "presentationalRole" })
    }

    // MARK: - Form Controls & Properties

    @Test func populatesFormControlRolesValuesAndStates() throws {
        let document = HTMLParser.parse(
            """
            <!doctype html>
            <html><body>
              <input id="search" type="search" required>
              <input id="combo" type="text" list="suggestions">
              <input id="pass" type="password" value="top-secret">
              <input id="qty" type="number" min="1" max="10" value="4" readonly>
              <input id="vol" type="range" min="0" max="100" value="75">
              <input id="chk" type="checkbox" aria-checked="mixed">
              <input id="rad" type="radio" checked disabled>
              <textarea id="bio">Line 1\nLine 2</textarea>
              <select id="single">
                <option value="a">Alpha</option>
                <option value="b" selected>Beta</option>
              </select>
              <select id="multi" multiple>
                <option value="1" selected>One</option>
                <option value="2" selected>Two</option>
                <option value="3">Three</option>
              </select>
              <input type="submit">
              <input type="reset">
              <details open><summary>More</summary><p>Details text</p></details>
              <div role="button" aria-pressed="true" aria-haspopup="menu">Actions</div>
              <div role="dialog" aria-modal="true" aria-label="Confirm">Body</div>
              <div role="grid"><table><tr><td>Cell</td></tr></table></div>
              <input id="bad" type="text" aria-invalid="true" autocomplete="username">
            </body></html>
            """
        )
        let focused = findElement(in: document) { $0["id"] == "search" }
        let registry = NodeRegistry()
        let tree = AccessibilityTreeBuilder.buildFullTree(
            document: document,
            frameId: "frame-1",
            registry: registry,
            focusedNode: focused
        )

        func nodeWithID(_ id: String) throws -> AutomationAXNode {
            try #require(
                tree.first { node in
                    guard let backendID = node.backendDOMNodeId else { return false }
                    return registry.node(for: backendID)?["id"] == id
                }
            )
        }

        let search = try nodeWithID("search")
        #expect(search.role == "searchbox")
        #expect(property("required", on: search)?.value == .bool(true))
        #expect(property("focused", on: search)?.value == .bool(true))
        #expect(property("focusable", on: search)?.value == .bool(true))
        #expect(property("editable", on: search)?.value == .string("plaintext"))

        let combo = try nodeWithID("combo")
        #expect(combo.role == "combobox")

        let password = try nodeWithID("pass")
        #expect(password.role == "textbox")
        #expect(password.value == nil)

        let number = try nodeWithID("qty")
        #expect(number.role == "spinbutton")
        #expect(property("readonly", on: number)?.value == .bool(true))
        #expect(property("editable", on: number) == nil)
        #expect(property("valuemin", on: number)?.value == .double(1))
        #expect(property("valuemax", on: number)?.value == .double(10))
        #expect(property("valuenow", on: number)?.value == .double(4))

        let slider = try nodeWithID("vol")
        #expect(slider.role == "slider")
        #expect(slider.value == "75")
        #expect(property("valuenow", on: slider)?.value == .double(75))

        let checkbox = try nodeWithID("chk")
        #expect(property("checked", on: checkbox)?.value == .string("mixed"))

        let radio = try nodeWithID("rad")
        #expect(radio.role == "radio")
        #expect(property("checked", on: radio)?.value == .string("true"))
        #expect(property("disabled", on: radio)?.value == .bool(true))
        #expect(property("focusable", on: radio) == nil)

        let textarea = try nodeWithID("bio")
        #expect(textarea.role == "textbox")
        #expect(property("multiline", on: textarea)?.value == .bool(true))
        #expect(textarea.value == "Line 1\nLine 2")

        let singleSelect = try nodeWithID("single")
        #expect(singleSelect.role == "combobox")
        #expect(singleSelect.value == "Beta")

        let multiSelect = try nodeWithID("multi")
        #expect(multiSelect.role == "listbox")
        #expect(property("multiselectable", on: multiSelect)?.value == .bool(true))
        #expect(multiSelect.value == "One, Two")

        let selectedOptions = tree.filter {
            !$0.ignored && $0.role == "option" && property("selected", on: $0)?.value == .bool(true)
        }
        #expect(selectedOptions.count == 3)

        #expect(tree.contains { !$0.ignored && $0.role == "button" && $0.name == "Submit" })
        #expect(tree.contains { !$0.ignored && $0.role == "button" && $0.name == "Reset" })

        let summary = try #require(tree.first { !$0.ignored && $0.role == "button" && $0.name == "More" })
        #expect(property("expanded", on: summary)?.value == .bool(true))

        let actions = try #require(
            tree.first { !$0.ignored && $0.role == "button" && $0.name == "Actions" }
        )
        #expect(property("pressed", on: actions)?.value == .string("true"))
        #expect(property("haspopup", on: actions)?.value == .string("menu"))

        let dialog = try #require(tree.first { !$0.ignored && $0.role == "dialog" })
        #expect(property("modal", on: dialog)?.value == .bool(true))

        let bad = try nodeWithID("bad")
        #expect(property("invalid", on: bad)?.value == .string("true"))
        #expect(property("autocomplete", on: bad)?.value == .string("username"))
    }

    // MARK: - Partial Tree, Query & Depth

    @Test func buildsPartialTreeWithAndWithoutRelatives() throws {
        let document = HTMLParser.parse(
            """
            <!doctype html>
            <html><body>
              <main>
                <button id="first">One</button>
                <button id="target">Two</button>
                <button id="third">Three</button>
              </main>
            </body></html>
            """
        )
        let registry = NodeRegistry()
        let target = try #require(findElement(in: document) { $0["id"] == "target" })

        let onlyTarget = AccessibilityTreeBuilder.buildPartialTree(
            for: target,
            document: document,
            frameId: "frame-1",
            registry: registry,
            fetchRelatives: false
        )
        #expect(onlyTarget.count == 1)
        #expect(onlyTarget[0].name == "Two")

        let withRelatives = AccessibilityTreeBuilder.buildPartialTree(
            for: target,
            document: document,
            frameId: "frame-1",
            registry: registry,
            fetchRelatives: true
        )
        let rolesAndNames = withRelatives.map { ($0.role, $0.name) }
        #expect(rolesAndNames.contains { $0.0 == "RootWebArea" })
        #expect(rolesAndNames.contains { $0.0 == "main" })
        #expect(rolesAndNames.contains { $0.0 == "button" && $0.1 == "One" })
        #expect(rolesAndNames.contains { $0.0 == "button" && $0.1 == "Two" })
        #expect(rolesAndNames.contains { $0.0 == "button" && $0.1 == "Three" })
        #expect(rolesAndNames.contains { $0.0 == "StaticText" && $0.1 == "Two" })
    }

    @Test func queriesTreeByRoleAccessibleNameAndSubtree() throws {
        let document = HTMLParser.parse(
            """
            <!doctype html>
            <html><body>
              <nav id="top"><a href="https://example.org/a">Save</a></nav>
              <main id="content">
                <button>Save</button>
                <button>Cancel</button>
                <img src="icon.png" alt="Badge">
              </main>
            </body></html>
            """
        )
        let registry = NodeRegistry()
        let content = try #require(findElement(in: document) { $0["id"] == "content" })

        let buttonsNamedSave = AccessibilityTreeBuilder.queryTree(
            root: content,
            document: document,
            frameId: "frame-1",
            registry: registry,
            accessibleName: "Save",
            role: "button"
        )
        #expect(buttonsNamedSave.count == 1)
        #expect(buttonsNamedSave[0].name == "Save")

        let allNamedSaveInMain = AccessibilityTreeBuilder.queryTree(
            root: content,
            document: document,
            frameId: "frame-1",
            registry: registry,
            accessibleName: "Save",
            role: nil
        )
        // Both the <button> and its child StaticText inside <main> carry accessibleName "Save";
        // the <a href>Save</a> inside <nav> is excluded by the subtree root.
        #expect(allNamedSaveInMain.map(\.role) == ["button", "StaticText"])

        // "img" query matches CDP's "image" role.
        let images = AccessibilityTreeBuilder.queryTree(
            root: document,
            document: document,
            frameId: "frame-1",
            registry: registry,
            accessibleName: "Badge",
            role: "img"
        )
        #expect(images.count == 1)
        #expect(images[0].role == "image")
    }

    /// Internals supply defaults, and content attributes override them.
    @Test func reflectsScriptedPropertiesAndInternalsDefaults() async throws {
        let page = Page(
            html: """
                <b>Volume</b><i id="text">Loud</i><div tabindex="0"></div>
                <x-switch></x-switch><x-switch role="button" aria-label="Own"></x-switch><script>
                  const div = document.querySelector("div");
                  div.role = "slider";
                  div.ariaValueNow = "5";
                  div.ariaLabelledByElements = [document.querySelector("b")];
                  div.ariaDescribedByElements = [document.querySelector("i")];
                  customElements.define("x-switch", class extends HTMLElement {
                    constructor() {
                      super();
                      const internals = this.attachInternals();
                      internals.role = "switch";
                      internals.ariaLabel = "Default";
                      internals.ariaChecked = "true";
                    }
                  });
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        let tree = AccessibilityTreeBuilder.buildFullTree(
            document: page.document,
            frameId: "frame-1",
            registry: NodeRegistry()
        )
        let slider = try #require(tree.first { $0.role == "slider" })
        #expect(slider.name == "Volume")
        #expect(slider.description == "Loud")
        #expect(property("valuenow", on: slider)?.value == .double(5))
        let control = try #require(tree.first { $0.role == "switch" })
        #expect(control.name == "Default")
        #expect(property("checked", on: control)?.value == .string("true"))
        #expect(tree.first { $0.role == "button" }?.name == "Own")
    }

    @Test func respectsMaxDepth() throws {
        let (_, _, shallow) = parseAndBuild(
            """
            <!doctype html>
            <html><body><main><div><button>Deep</button></div></main></body></html>
            """,
            maxDepth: 1
        )
        #expect(shallow.contains { !$0.ignored && $0.role == "RootWebArea" })
        #expect(shallow.contains { !$0.ignored && $0.role == "main" })
        #expect(!shallow.contains { !$0.ignored && $0.role == "button" })
    }
}
