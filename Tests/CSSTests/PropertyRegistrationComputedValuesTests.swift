import DOM
import Testing

@testable import CSS

struct PropertyRegistrationComputedValuesTests {
    @Test func valuesResolveBeforeInheritance() {
        let root = Node(tag: "main")
        let parent = Node(tag: "section")
        let child = Node(tag: "span")
        root.append(Node(tag: "div"))
        root.append(parent)
        root.append(Node(tag: "div"))
        parent.append(child)
        for (syntax, initial, value, expected) in [
            ("<number>+", "1", "sibling-index() calc(1em / 4px)", "2 5"),
            ("<integer>#", "0", "calc(sibling-count() / 2), calc(-1em / 8px)", "2, -2"),
            (
                "<transform-function>+", "scale(1)", "translateY(calc(10% + 1em)) skewX(.25turn)",
                "translateY(calc(10% + 20px)) skewX(90deg)"
            ),
            ("<angle>", "0deg", "calc(sibling-index() * 0.25turn)", "180deg"),
            ("<time>", "0s", "calc(1em / 5px * 50ms)", "0.2s"),
            (
                "<resolution>#", "1dppx", "calc(sibling-count() * 96dpi), calc(-1em / 1px * 1x)",
                "3dppx, 0dppx"
            ),
            (
                "<transform-function>#", "scale(1)", "translateX(2em), rotate(calc(sibling-index() * 30deg))",
                "translateX(40px), rotate(60deg)"
            ),
            (
                "<transform-list>", "scale(1)",
                "translate(calc(1em + 5px), 25%) rotate(.5turn) scale(sibling-count())",
                "translate(25px, 25%) rotate(180deg) scale(3)"
            ),
        ] {
            let sheet = StyleSheet(
                """
                @property --v { syntax: "\(syntax)"; inherits: true; initial-value: \(initial); }
                section { font-size:20px; --v: \(value); }
                span { font-size:10px; --result:var(--v); }
                """,
                viewportWidth: 320
            )
            let style = sheet.style(for: parent)
            #expect(style["--v"] == expected, "\(syntax)")
            #expect(sheet.style(for: child, inheriting: style)["--result"] == expected, "\(syntax)")
            #expect(
                PropertyRegistration(unquotedSyntax: syntax, inherits: true, initialValue: value) == nil,
                "\(syntax)"
            )
        }
    }

    @Test func incorrectTypesStayInvalid() {
        for (syntax, initial, invalid) in [
            ("<time>", "0s", "calc(sibling-index() * 1deg)"),
            ("<integer>", "1", "1.5"),
            ("<number>", "1", "calc(2em + 10px)"),
            ("<transform-function>", "scale(1)", "translateZ(10%)"),
            ("<transform-function>", "scale(1)", "rotate(1em)"),
        ] {
            let registration = PropertyRegistration(
                unquotedSyntax: syntax,
                inherits: true,
                initialValue: initial
            )
            #expect(registration != nil)
            #expect(registration?.normalizedValue(invalid) == nil, "\(syntax)")
        }
    }
}
