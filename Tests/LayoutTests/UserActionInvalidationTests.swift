import CoreGraphics
import DOM
import Graphics
import HTML
import Layout
import Testing

@Suite("Dynamic selector invalidation")
struct UserActionInvalidationTests {
    @Test func paintOnlyActionStylesMatchFreshLayout() throws {
        let document = HTMLParser.parse("<button>control</button><p>copy</p>")
        let control = try #require(document.descendants.first { $0.tag == "button" })
        let engine = LayoutEngine(
            document,
            css: "button:hover { background-color: #040506 }",
            viewport: CGSize(width: 120, height: 80),
            images: [:],
            fonts: [:]
        )
        let initial = engine.paint(scroll: 0)

        control.userActionState.insert(.hover)
        #expect(engine.updateUserActions(.hover))
        let updated = engine.paint(scroll: 0)
        let fresh = LayoutEngine(
            document,
            css: "button:hover { background-color: #040506 }",
            viewport: CGSize(width: 120, height: 80),
            images: [:],
            fonts: [:]
        ).paint(scroll: 0)

        #expect(updated.frames == initial.frames)
        #expect(updated.frames == fresh.frames)
        #expect(fillColor(Color(4 / 255, 5 / 255, 6 / 255, 1), in: updated.displayList.commands))
        #expect(
            fillColor(Color(4 / 255, 5 / 255, 6 / 255, 1), in: updated.displayList.commands)
                == fillColor(Color(4 / 255, 5 / 255, 6 / 255, 1), in: fresh.displayList.commands)
        )
    }

    @Test func cachedTextCommandsRefreshWhenAnActionChangesColor() throws {
        let document = HTMLParser.parse("<button>control</button>")
        let control = try #require(document.descendants.first { $0.tag == "button" })
        let engine = LayoutEngine(
            document,
            css: "button:hover { color: #010203 }",
            viewport: CGSize(width: 120, height: 80),
            images: [:],
            fonts: [:]
        )

        control.userActionState.insert(.hover)
        #expect(engine.updateUserActions(.hover))

        #expect(
            textColor(named: "control", in: engine.paint(scroll: 0).displayList.commands)
                == Color(1 / 255, 2 / 255, 3 / 255, 1)
        )
    }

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

    private func fillColor(_ expected: Color, in commands: [DrawCommand]) -> Bool {
        for command in commands {
            switch command {
            case .fill(_, let color, _) where color == expected:
                return true
            case .group(_, _, let children):
                if fillColor(expected, in: children) { return true }
            default: break
            }
        }
        return false
    }

    private func textColor(named text: String, in commands: [DrawCommand]) -> Color? {
        for command in commands {
            switch command {
            case .text(let value, _, let color, _, _) where value == text:
                return color
            case .group(_, _, let children):
                if let color = textColor(named: text, in: children) { return color }
            default: break
            }
        }
        return nil
    }
}
