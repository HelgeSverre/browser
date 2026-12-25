import CSS
import DOM
import Foundation
import Graphics
import HTML
import Layout
import Networking
import Testing

@testable import Web

@Suite struct FormStateSelectorTests {
    private static let controls = """
        <form id=form><input id=text required placeholder=""><input id=filled value=x placeholder=p>
        <input id=slider type=range required><input id=fixed readonly placeholder=p>
        <textarea id=area placeholder=p>
        </textarea><select id=list required><option id=first>
        <option id=chosen selected></select><fieldset disabled><input id=off placeholder=p>
        <button id=early></button></fieldset><input id=box type=checkbox checked>
        <input id=date type=date placeholder=p><button id=late></button></form>
        <input id=low type=number min=2 value=1><input id=even type=number min=2 value=2>
        <input id=empty type=number max=2><input id=barred type=number min=2 value=1 readonly>
        <input id=night type=time min=22:00 max=02:00 value=23:00>
        <input id=noon type=time min=22:00 max=02:00 value=12:00>
        <div id=host contenteditable><b id=child></b><i id=locked contenteditable=false></i></div>
        <details id=shown open></details><details id=folded></details><dialog id=dialog open></dialog>
        """

    @Test(arguments: [
        (":required", "text list"),
        ("input:optional", "filled slider fixed off box date low even empty barred night noon"),
        ("textarea:optional, select:optional, button:optional", "area"),
        (":read-write", "text filled area date low even empty night noon host child"),
        ("input:read-only", "slider fixed off box barred"),
        ("div :read-only, option:read-only", "first chosen locked"),
        (":placeholder-shown", "text fixed area off"),
        (":default", "chosen early box"),
        (":in-range", "slider even empty night"),
        (":out-of-range", "low noon"),
        ("fieldset:has(:placeholder-shown) :default", "early"),
        ("input[min]:not(:in-range, :out-of-range)", "barred"),
        (":open", "shown dialog"),
        ("details:not(:open)", "folded"),
        (":user-valid, :user-invalid, :target", ""),
    ])
    func stateSelectorsMatchTheControlsTheyDescribe(selector: String, expected: String) throws {
        let document = HTMLParser.parse(Self.controls)
        let parsed = try #require(ElementSelector(validating: selector))
        let matched = document.descendants.filter { parsed.matches($0) }.compactMap { $0["id"] }
        #expect(matched.joined(separator: " ") == expected)
    }

    private func page(_ html: String, at url: String = "https://example.org/") async throws -> Page {
        let page = Page(html: html, url: URL(string: url)!)
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        return page
    }

    private func matches(_ selector: String, in page: Page) -> [String] {
        let selector = ElementSelector(selector)
        return page.document.descendants.filter { selector.matches($0) }.compactMap { $0["id"] }
    }

    private func send(_ action: DocumentInput.Action, to page: Page) async throws -> Page.TaskUpdate? {
        try await page.runDueTask(
            session: BrowserSession(),
            input: DocumentInput(documentID: ObjectIdentifier(page.document), action: action)
        )
    }

    private func type(_ key: String, into page: Page) async throws -> Page.TaskUpdate? {
        try await send(.key(KeyboardEventDetails(key: key, code: key), down: true), to: page)
    }

    @Test func userValidityStartsWithACommittedEditOrASubmission() async throws {
        let page = try await page(
            """
            <form id=form onsubmit="return false"><input id=mail type=email>
            <input id=name required><input id=box type=checkbox required><button id=send></button>
            </form><input id=other form=form value=x><button id=reset form=form type=reset></button>
            <script>box.click(); box.click(); form.checkValidity()</script>
            """
        )
        defer { page.close() }
        func element(_ id: String) throws -> Node { try #require(page.document.elementByID(.unicode(id))) }
        func click(_ id: String) async throws {
            let target = ObjectIdentifier(try element(id))
            for phase in [DocumentInput.PointerPhase.down, .up] {
                _ = try await send(.pointer(phase, target: target, focus: nil, mouse: .init()), to: page)
            }
        }
        #expect(matches(":user-valid, :user-invalid", in: page) == [])

        _ = try await send(.focus(ObjectIdentifier(try element("mail"))), to: page)
        _ = try await type("a", into: page)
        #expect(matches(":user-invalid", in: page) == [])
        _ = try await send(.focus(nil), to: page)
        #expect(matches(":user-invalid", in: page) == ["mail"])
        #expect(matches(":user-valid", in: page) == [])
        _ = try await send(.focus(ObjectIdentifier(try element("mail"))), to: page)
        _ = try await type("Backspace", into: page)
        #expect(matches(":user-valid", in: page) == ["mail"])

        try await click("box")
        #expect(matches(":user-valid", in: page) == ["mail", "box"])
        try await click("send")
        #expect(matches(":user-invalid", in: page) == ["name"])
        #expect(matches(":user-valid", in: page) == ["mail", "box", "other"])
        try await click("reset")
        #expect(matches(":user-valid, :user-invalid", in: page) == [])

        for (keepsTyping, expected) in [(false, []), (true, ["name"])] {
            _ = try await send(.focus(ObjectIdentifier(try element("name"))), to: page)
            _ = try await type("a", into: page)
            try element("form").resetForm()
            if keepsTyping { _ = try await type("b", into: page) }
            _ = try await send(.focus(nil), to: page)
            #expect(matches(":user-valid, :user-invalid", in: page) == expected)
        }
    }

    @Test(arguments: ["font: inherit", "caret-color: red"])
    func typingKeepsInheritanceThroughAnonymousTableBoxes(style: String) async throws {
        let page = try await page(
            """
            <style>
            div { display: table; font: 30px monospace; --fill: #00f } div > * { display: table-cell }
            input { background: var(--fill); \(style) } input:placeholder-shown { opacity: 0.5 }
            </style>
            <div><b>a</b><input placeholder=p></div>
            """
        )
        defer { page.close() }
        let viewport = CGSize(width: 600, height: 200)
        let field = try #require(page.document.descendants.first { $0.tag == "input" })
        var layout: LayoutEngine? = page.makeLayout(viewport: viewport)
        let retained = layout
        _ = try await send(.focus(ObjectIdentifier(field)), to: page)?.applyLayout(to: &layout)
        for key in ["a", "Home", "Delete"] {
            _ = try #require(try await type(key, into: page)).applyLayout(to: &layout)
            #expect(layout === retained)
            let result = try #require(layout).paint(scroll: 0)
            let fresh = page.makeLayout(viewport: viewport).paint(scroll: 0)
            #expect(result.frames[ObjectIdentifier(field)] == fresh.frames[ObjectIdentifier(field)])
            #expect(result.displayList.commands.contains(where: Self.paintsBlue))
        }
    }

    private static func paintsBlue(_ command: DrawCommand) -> Bool {
        switch command {
        case .fill(_, let color, _): color == Color(0, 0, 1, 1)
        case .group(_, _, let children): children.contains(where: paintsBlue)
        default: false
        }
    }

    @Test func attributeChangesUpdateFormStates() async throws {
        let page = try await page(
            """
            <style>
            p { height: 10px } :required ~ p { height: 20px } :placeholder-shown ~ p { width: 30px }
            :out-of-range ~ p { padding-top: 5px }
            </style>
            <input id=text><input id=number type=number value=3 min=1><p></p>
            <button onclick="text.required = true; text.placeholder = 'p'; number.min = 4"></button>
            """
        )
        defer { page.close() }
        let viewport = CGSize(width: 300, height: 200)
        let paragraph = ObjectIdentifier(try #require(page.document.descendants.first { $0.tag == "p" }))
        let button = ObjectIdentifier(try #require(page.document.descendants.first { $0.tag == "button" }))
        var layout: LayoutEngine? = page.makeLayout(viewport: viewport)
        #expect(layout?.paint(scroll: 0).frames[paragraph]?.height == 10)
        for phase in [DocumentInput.PointerPhase.down, .up] {
            let update = try await send(.pointer(phase, target: button, focus: nil, mouse: .init()), to: page)
            _ = update?.applyLayout(to: &layout)
        }
        let current = layout ?? page.makeLayout(viewport: viewport)
        #expect(current.paint(scroll: 0).frames[paragraph]?.size == CGSize(width: 30, height: 25))
    }

    @Test func typingKeepsTheCascadeAndRestylesOnlyDependentElements() async throws {
        let page = try await page(
            """
            <style>
            p { height: 10px } form:has(:placeholder-shown) p { height: 30px }
            input:invalid { width: 40px } form:has(:user-invalid) p { height: 50px }
            </style>
            <form><input type=email placeholder=p><p></p></form><footer>end</footer>
            """
        )
        defer { page.close() }
        let viewport = CGSize(width: 300, height: 200)
        let field = try #require(page.document.descendants.first { $0.tag == "input" })
        let paragraph = try #require(page.document.descendants.first { $0.tag == "p" })
        let engine = page.makeLayout(viewport: viewport)
        var layout: LayoutEngine? = engine
        #expect(engine.paint(scroll: 0).frames[ObjectIdentifier(paragraph)]?.height == 30)

        func expectRetained(_ update: Page.TaskUpdate?, paragraph height: Double, field width: Double) throws
        {
            #expect(try #require(update).applyLayout(to: &layout))
            #expect(layout === engine)
            let result = engine.paint(scroll: 0)
            let fresh = page.makeLayout(viewport: viewport).paint(scroll: 0)
            #expect(result.frames == fresh.frames)
            #expect(result.frames[ObjectIdentifier(paragraph)]?.height == CGFloat(height))
            let hasNarrowField = (result.frames[ObjectIdentifier(field)]?.width ?? 0) < 60
            #expect(hasNarrowField == (width == 40))
        }
        let focused = try await send(.focus(ObjectIdentifier(field)), to: page)
        _ = try #require(focused).applyLayout(to: &layout)
        try expectRetained(try await type("a", into: page), paragraph: 10, field: 40)
        try expectRetained(try await type("Home", into: page), paragraph: 10, field: 40)
        try expectRetained(try await send(.focus(nil), to: page), paragraph: 50, field: 40)
        _ = try await send(.focus(ObjectIdentifier(field)), to: page)?.applyLayout(to: &layout)
        try expectRetained(try await type("Delete", into: page), paragraph: 30, field: 0)
    }

    @Test func targetFollowsFragmentNavigationButNotHistoryState() async throws {
        let page = try await page(
            """
            <style>p { height: 10px } p:target { height: 30px }</style>
            <main id=main><p id=one></p><p id="two words"></p><a id=named name=anchor></a></main>
            <a id=link href="#one">link</a>
            """,
            at: "https://example.org/#one"
        )
        defer { page.close() }
        #expect(matches(":target, main:has(:target)", in: page) == ["main", "one"])
        let viewport = CGSize(width: 300, height: 200)
        let one = try #require(page.document.elementByID("one"))
        var layout: LayoutEngine? = page.makeLayout(viewport: viewport)
        let retained = layout
        func height() -> CGFloat? { retained?.paint(scroll: 0).frames[ObjectIdentifier(one)]?.height }
        #expect(height() == 30)

        for (fragment, target) in [
            ("#two%20words", ["two words"]), ("#anchor", ["named"]), ("#missing", []), ("#top", []),
            ("#one", ["one"]), ("#", []),
        ] {
            page.updateFragment(to: URL(string: "https://example.org/" + fragment)!)
            page.restyleTarget(in: layout)
            #expect(matches(":target", in: page) == target)
            #expect(height() == (target == ["one"] ? 30 : 10))
        }
        #expect(matches("main:has(:target)", in: page) == [])

        let first = try #require(page.history.entry(offset: -1))
        #expect(page.traverse(to: first))
        page.restyleTarget(in: layout)
        #expect(height() == 30)

        let link = ObjectIdentifier(try #require(page.document.elementByID("link")))
        page.updateFragment(to: URL(string: "https://example.org/#missing")!)
        for phase in [DocumentInput.PointerPhase.down, .up] {
            let update = try await send(.pointer(phase, target: link, focus: nil, mouse: .init()), to: page)
            _ = update?.applyLayout(to: &layout)
            if let link = update?.link, let destination = link.destination {
                page.updateFragment(to: destination)
                page.restyleTarget(in: layout)
            }
        }
        #expect(matches(":target", in: page) == ["one"])
        #expect(layout === retained)
        #expect(height() == 30)
    }

    @Test func scriptsMoveTheTargetWithTheFragmentAndBack() async throws {
        let page = try await page(
            """
            <p id=a></p><p id=b></p><script>
            const log = [], at = () => document.querySelector(":target")?.id ?? "none";
            log.push(at());
            location.hash = "a"; log.push(at());
            location.hash = "b"; log.push(at());
            history.pushState(null, "", "#a"); log.push(at());
            b.id = "c"; log.push(at());
            onpopstate = () => { log.push(at()); document.title = log.join(); };
            history.go(-2);
            </script>
            """
        )
        defer { page.close() }
        for _ in 0..<3 { _ = try await page.runDueTask(session: BrowserSession()) }
        #expect(page.title == "none,a,b,b,c,a")
    }
}
