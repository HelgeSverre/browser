import CSS
import DOM
import Foundation
import HTML
import Layout
import Networking
import Testing

@testable import Web

@Suite struct FormStateSelectorTests {
    private static let controls = """
        <form id=form><input id=text required placeholder=""><input id=filled value=x placeholder=p>
        <input id=slider type=range required><input id=fixed readonly placeholder=p>
        <textarea id=area placeholder=p></textarea><select id=list required><option id=first>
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

    @Test func typingKeepsTheCascadeAndRestylesOnlyDependentElements() async throws {
        let page = try await page(
            """
            <style>
            p { height: 10px } form:has(:placeholder-shown) p { height: 30px }
            input:invalid { width: 40px }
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
        _ = try await send(.focus(ObjectIdentifier(field)), to: page)?.applyLayout(to: &layout)
        try expectRetained(try await type("Delete", into: page), paragraph: 30, field: 0)
    }
}
