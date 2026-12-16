import CSS
import DOM
import Testing

@Suite("CSS declaration recovery")
struct DeclarationTests {
    @Test("recovery keeps declarations after an escaped closing brace")
    func escapedBraceDoesNotCloseRule() {
        let node = Node(tag: "div", attributes: ["class": "parser"])
        let sheet = StyleSheet(
            #".parser { margin: 0 5em 1em; padding: 0 1em; width: 2em; height: 1em; error: \}; background: yellow; color: blue; } .parser { height: 3em; }"#,
            viewportWidth: 800
        )
        let style = sheet.style(for: node)

        #expect(style["margin-right"] == "5em")
        #expect(style["padding-left"] == "1em")
        #expect(style["width"] == "2em")
        #expect(style["height"] == "3em")
        #expect(style["background-color"] == "yellow")
        #expect(style["color"] == "blue")
        #expect(style["error"] == nil)
    }

    @Test("invalid declarations do not replace earlier valid values")
    func invalidDeclarationsAreDiscarded() {
        let node = Node(tag: "div", attributes: ["class": "parser"])
        let sheet = StyleSheet(
            ".parser { width: 2em; border: 1px solid black; background: yellow; width: 200; border: 5em solid red ! error; background: red pink; }",
            viewportWidth: 800
        )
        let style = sheet.style(for: node)

        #expect(style["width"] == "2em")
        #expect(style["border-top-width"] == "1px")
        #expect(style["border-top-style"] == "solid")
        #expect(style["border-top-color"] == "black")
        #expect(style["background-color"] == "yellow")
    }

    @Test("background none resets the prior layers")
    func backgroundNoneResetsPriorBackground() {
        let node = Node(tag: "div", attributes: ["class": "picture"])
        let sheet = StyleSheet(
            ".picture { background: red url(example.png) right bottom / cover no-repeat fixed content-box; background: none; }",
            viewportWidth: 800
        )
        let style = sheet.style(for: node)

        #expect(style["background-color"] == "transparent")
        #expect(style["background-image"] == "none")
        #expect(style["background-position"] == "0% 0%")
        #expect(style["background-size"] == "auto")
        #expect(style["background-repeat"] == "repeat")
        #expect(style["background-attachment"] == "scroll")
        #expect(style["background-origin"] == "padding-box")
        #expect(style["background-clip"] == "border-box")
    }

    @Test("border shorthands supply defaults and reset every side")
    func borderDefaultsAndReset() {
        let node = Node(tag: "div", attributes: ["class": "edge"])
        let sheet = StyleSheet(
            ".edge { border: solid; border-bottom: red solid; border-top: 0; }",
            viewportWidth: 800
        )
        let style = sheet.style(for: node)

        #expect(style["border-left-width"] == "medium")
        #expect(style["border-left-style"] == "solid")
        #expect(style["border-left-color"] == "currentcolor")
        #expect(style["border-bottom-width"] == "medium")
        #expect(style["border-bottom-style"] == "solid")
        #expect(style["border-bottom-color"] == "red")
        #expect(style["border-top-width"] == "0")
        #expect(style["border-top-style"] == "none")
        #expect(style["border-top-color"] == "currentcolor")
    }

    @Test("comments and deeply nested at-rules recover without unbounded recursion")
    func commentsAndNestedRulesRecoverSafely() {
        let nestedOpen = String(repeating: "@media screen {", count: 80)
        let nestedClose = String(repeating: "}", count: 80)
        let node = Node(tag: "div", attributes: ["class": "safe"])
        let sheet = StyleSheet(
            "/* } .safe { color: broken } */ .safe { color: green; content: \"/* literal */\"; } \(nestedOpen) .safe { color: red; } \(nestedClose)",
            viewportWidth: 800
        )

        #expect(sheet.style(for: node)["color"] == "green")
    }
}
