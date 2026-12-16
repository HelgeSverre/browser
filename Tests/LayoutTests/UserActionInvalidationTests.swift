import CoreGraphics
import DOM
import HTML
import Layout
import Testing

@Suite("Dynamic selector invalidation")
struct UserActionInvalidationTests {
    @Test func stateChangesRebuildOnlyWhenTheyCanChangeMatchingRules() throws {
        let document = HTMLParser.parse("<main><div></div><button>control</button><p>copy</p></main>")
        let nodes = document.descendants
        let unrelated = try #require(nodes.first { $0.tag == "div" })
        let control = try #require(nodes.first { $0.tag == "button" })
        let engine = LayoutEngine(
            document,
            css: """
                body { margin: 0 }
                button:hover + p { margin-top: 9px }
                main:has(> button:focus)::before { content: '+'; display: block; height: 7px }
                """,
            viewport: CGSize(width: 120, height: 80),
            images: [:],
            fonts: [:]
        )

        unrelated.userActionState.insert(.hover)
        #expect(!engine.updateUserActions(.hover))

        control.userActionState.insert(.hover)
        #expect(engine.updateUserActions(.hover))

        control.userActionState.remove(.hover)
        #expect(engine.updateUserActions(.hover))

        control.userActionState.insert([.focus, .focusWithin])
        #expect(engine.updateUserActions([.focus, .focusWithin]))
        let text = engine.paint(scroll: 0).displayList.commands.compactMap { command -> String? in
            if case .text(let value, _, _, _, _) = command { return value }
            return nil
        }
        #expect(text.contains("+"))
    }

    @Test func mediaChangesRefreshTheDynamicSelectorIndex() throws {
        let document = HTMLParser.parse("<button>control</button><p>copy</p>")
        let control = try #require(document.descendants.first { $0.tag == "button" })
        let paragraph = try #require(document.descendants.first { $0.tag == "p" })
        let engine = LayoutEngine(
            document,
            css: "p { height: 8px } @media (min-width:100px) { button:hover + p { height: 24px } }",
            viewport: CGSize(width: 80, height: 80),
            images: [:],
            fonts: [:]
        )

        control.userActionState.insert(.hover)
        #expect(!engine.updateUserActions(.hover))

        engine.resize(to: CGSize(width: 120, height: 80))
        #expect(engine.paint(scroll: 0).frames[ObjectIdentifier(paragraph)]?.height == 24)
        control.userActionState.remove(.hover)
        #expect(engine.updateUserActions(.hover))
        #expect(engine.paint(scroll: 0).frames[ObjectIdentifier(paragraph)]?.height == 8)
    }
}
