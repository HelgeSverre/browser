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
            """
            .parser {
                width: 2em; border: 1px solid black; background: yellow; border-radius: max(1px, 2%);
                width: 200; border: 5em solid red ! error; background: red pink;
                background: sin(1); border-radius: sign(-2px);
            }
            """,
            viewportWidth: 800
        )
        let style = sheet.style(for: node)

        #expect(style["width"] == "2em")
        #expect(style["border-top-width"] == "1px")
        #expect(style["border-top-style"] == "solid")
        #expect(style["border-top-color"] == "black")
        #expect(style["border-top-left-radius"] == "max(1px, 2%)")
        #expect(style["background-color"] == "yellow")
    }

    @Test func colorMixRespectsFallbacksAndCustomProperties() {
        let sheet = StyleSheet(
            """
            p { --ink: #00f; color: color-mix(in srgb, red, lime);
                color: color-mix(in srgb, red 110%, blue);
                background: color-mix(in oklab, var(--ink) 50%, transparent);
                background: color-mix(in unknown-space, red, blue) }
            """,
            viewportWidth: 320
        )
        let style = sheet.style(for: Node(tag: "p"))
        #expect(style["color"].flatMap(parseColor) == SIMD4<Float>(0.5, 0.5, 0, 1))
        let background = style["background-color"].flatMap(parseColor)
        #expect(background != nil)
        if let background {
            #expect(abs(background.x) < 0.001)
            #expect(abs(background.y) < 0.001)
            #expect(abs(background.z - 1) < 0.001)
            #expect(abs(background.w - 0.5) < 0.001)
        }
    }

    @Test("CSS numbers distinguish exponents from units and reject incomplete decimals")
    func numericDeclarations() {
        let style = StyleSheet.inlineStyle(
            """
            font-weight: +4.2e2; font-weight: 0xA; font-weight: 7.e2;
            font-width: calc(4e1% * 2); font-width: calc(50% + 1em);
            width: .5em; width: 1e+em;
            opacity: 5E+1%; opacity: 1e999
            """
        )
        #expect(style.value(for: "font-weight") == "420")
        #expect(style.value(for: "font-width") == "calc(80%)")
        #expect(style.value(for: "width") == "0.5em")
        #expect(style.value(for: "opacity") == "0.5")
    }

    @Test("CSS escapes participate in declaration names and priorities")
    func escapedIdentifiersAndImportantPriority() {
        let node = Node(tag: "div", attributes: ["class": "subject"])
        var warnings: [String] = []
        let parsed = StyleSheet.parseAuthorSheet(
            #"""
            .subject { c\6Flor: red !\69mportant; color: green;
              --note: \💡; /* ; */ MISS\49NG: 1;
              --\31Tone: blue; --\31tone: green; background-color: var(--\31Tone); }
            """#,
            viewportWidth: 800
        ) { name, line, column in
            warnings.append("\(name)@\(line):\(column)")
        }
        let sheet = StyleSheet(authorSheets: [parsed], userAgent: "", viewportWidth: 800)

        let style = sheet.style(for: node)

        #expect(warnings == ["missing@2:24"])
        #expect(style["--note"] == #"\💡"#)
        #expect(style["color"] == "red")
        #expect(style["background-color"] == "blue")
    }

    @Test("semicolon inside a braced custom-property value remains a component value")
    func bracedCustomPropertyValueDoesNotSplitDeclarations() {
        let node = Node(tag: "div", attributes: ["class": "subject"])
        let sheet = StyleSheet(
            ".subject { --component: { before; after: value }; color: var(--component); border-color: var(--missing, { fallback; nested: (value) }); background-color: green; }",
            viewportWidth: 800
        )

        let style = sheet.style(for: node)

        #expect(style["color"] == "{ before; after: value }")
        #expect(style["border-top-color"] == "{ fallback; nested: (value) }")
        #expect(style["background-color"] == "green")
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

    @Test("Radius axes expand independently and cascade as physical corners")
    func cornerRadiusExpansion() {
        let sheet = StyleSheet(
            """
            p { --curve: 3px 20% 7px / 4px 10px; border-radius: var(--curve);
                border-top-right-radius: 2em;
                border-radius: / 4px; border-radius: 8px /; border-radius: 6px // 1em;
                border-bottom-left-radius: -3px 2px; border-radius: 10% 2 3px }
            """,
            viewportWidth: 320
        )
        let style = sheet.style(for: Node(tag: "p"))
        #expect(style["border-top-left-radius"] == "3px 4px")
        #expect(style["border-top-right-radius"] == "2em")
        #expect(style["border-bottom-right-radius"] == "7px 4px")
        #expect(style["border-bottom-left-radius"] == "20% 10px")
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
            """
            /* } .safe { color: broken } */
            .safe {
                @unknown { color: red }
                color: green;
                --words: left/* { ; } */right;
                content: "/* literal */";
            }
            \(nestedOpen) .safe { color: red; } \(nestedClose)
            """,
            viewportWidth: 800
        )

        let style = sheet.style(for: node)
        #expect(style["color"] == "red")
        #expect(style["--words"] == "left/* { ; } */right")
        #expect(style["content"] == #""/* literal */""#)
    }

    @Test("shorthands accept CSS-wide revert keywords and case-insensitive border widths")
    func shorthandsHandleRevertAndCaseInsensitiveWidths() {
        let node = Node(tag: "div")
        let sheet = StyleSheet(
            """
            div {
                border: THICK solid blue;
                background: red;
                background: revert;
                white-space: pre;
                white-space: revert-layer;
            }
            """,
            viewportWidth: 800
        )

        let style = sheet.style(for: node)
        #expect(style["border-top-width"] == "THICK")
        #expect(style["border-top-style"] == "solid")
        #expect(style["border-top-color"] == "blue")
        #expect(style["background-color"] != "red")
        #expect(style["text-wrap-mode"] != "nowrap")
    }
}
