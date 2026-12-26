import DOM
import Testing

@testable import CSS

@Suite("Selection highlight cascade")
struct SelectionStyleTests {
    @Test func selectionCascadeAndInheritance() {
        let parent = Node(tag: "p", attributes: ["id": "lead", "class": "entry"])
        let child = Node(tag: "em")
        let nested = Node(tag: "span")
        parent.append(child)
        child.append(nested)
        let sheet = StyleSheet(
            """
            p { color: navy; width: 40px }
            #lead::selection, em { color: purple }
            .entry::selection { color: red }
            p::selection { background: yellow; width: 80px !important }
            p::selection { background-color: lime }
            p > em::selection { background-color: transparent; color: red }
            em::selection { color: blue !important }
            """,
            viewportWidth: 320
        )
        let parentStyle = sheet.style(for: parent)
        let childStyle = sheet.style(for: child, inheriting: parentStyle)
        let nestedStyle = sheet.style(for: nested, inheriting: childStyle)
        let normal = SIMD4<Float>(0, 0, 0, 1)
        let parentHighlight = sheet.selectionStyle(for: parent, originatingStyle: parentStyle)
        let childHighlight = sheet.selectionStyle(
            for: child,
            originatingStyle: childStyle,
            inheriting: parentHighlight
        )
        let nestedHighlight = sheet.selectionStyle(
            for: nested,
            originatingStyle: nestedStyle,
            inheriting: childHighlight
        )

        #expect(parentStyle["color"] == "navy")
        #expect(parentStyle["width"] == "40px")
        #expect(parentStyle["background-color"] == nil)
        #expect(childStyle["color"] == "purple")
        #expect(parentHighlight.colors(currentColor: normal)?.foreground == parseColor("purple"))
        #expect(parentHighlight.colors(currentColor: normal)?.background == parseColor("lime"))
        #expect(childHighlight.colors(currentColor: normal)?.foreground == parseColor("blue"))
        #expect(childHighlight.colors(currentColor: normal)?.background == SIMD4<Float>.zero)
        #expect(nestedHighlight == childHighlight)
    }

    @Test func selectionCurrentColorAndVariablesUseTheOriginatingElement() {
        let parent = Node(tag: "p")
        let child = Node(tag: "em")
        let nested = Node(tag: "span")
        parent.append(child)
        child.append(nested)
        let sheet = StyleSheet(
            """
            @property --ink { syntax: "*"; inherits: false; initial-value: teal }
            p { color: navy; --tint: red }
            em { color: green; --ink: yellow }
            p::selection { color: currentColor; background: var(--paint); --tint: blue; --paint: currentColor }
            em::selection { background: var(--ink) }
            span::selection { background-color: var(--tint); color: var(--missing) }
            """,
            viewportWidth: 320
        )
        let parentStyle = sheet.style(for: parent)
        let childStyle = sheet.style(for: child, inheriting: parentStyle)
        let nestedStyle = sheet.style(for: nested, inheriting: childStyle)
        let navy = SIMD4<Float>(0, 0, 128.0 / 255.0, 1)
        let green = SIMD4<Float>(0, 128.0 / 255.0, 0, 1)
        let parentHighlight = sheet.selectionStyle(for: parent, originatingStyle: parentStyle)
        let childHighlight = sheet.selectionStyle(
            for: child,
            originatingStyle: childStyle,
            inheriting: parentHighlight
        )
        let nestedHighlight = sheet.selectionStyle(
            for: nested,
            originatingStyle: nestedStyle,
            inheriting: childHighlight
        )

        #expect(parentHighlight.colors(currentColor: navy)?.background == navy)
        #expect(parentHighlight.colors(currentColor: green)?.background == green)
        #expect(childHighlight.colors(currentColor: green)?.background == parseColor("yellow"))
        #expect(nestedHighlight.colors(currentColor: green)?.background == parseColor("red"))
        #expect(nestedHighlight.colors(currentColor: green) != nil)
        #expect(nestedHighlight.colors(currentColor: green)?.foreground == nil)
    }

    @Test func selectionRollsBackDeclaredAndSubstitutedKeywords() {
        let sheet = StyleSheet(
            """
            p::selection { color: green; background: yellow; --tint: blue }
            p::selection { color: red; color: revert-rule; background: var(--none, revert-rule) }
            em::selection { color: var(--tint); --tint: green }
            em::selection { color: env(none, revert-rule); --tint: var(--none, revert-rule) }
            """,
            viewportWidth: 320
        )
        let normal = SIMD4<Float>(0, 0, 0, 1)
        let ruled = sheet.selectionStyle(for: Node(tag: "p"), originatingStyle: [:])
        #expect(ruled.colors(currentColor: normal)?.foreground == parseColor("green"))
        #expect(ruled.colors(currentColor: normal)?.background == parseColor("yellow"))
        let substituted = sheet.selectionStyle(for: Node(tag: "em"), originatingStyle: [:])
        #expect(substituted.colors(currentColor: normal)?.foreground == parseColor("green"))
    }

    @Test func selectionDefaultsArePairedUnlessAColorIsSpecified() {
        let sheet = StyleSheet(
            """
            p::selection { padding: 50px; --ink: red }
            em::selection { color: unset }
            span::selection { background-color: transparent }
            b::selection { color: revert }
            """,
            viewportWidth: 320
        )
        let normal = SIMD4<Float>(0, 0, 0, 1)
        let parent = sheet.selectionStyle(for: Node(tag: "p"), originatingStyle: [:])
        #expect(parent.colors(currentColor: normal) == nil)
        let reverted = sheet.selectionStyle(for: Node(tag: "b"), originatingStyle: [:], inheriting: parent)
        #expect(reverted.colors(currentColor: normal) == nil)

        for tag in ["em", "span"] {
            let highlight = sheet.selectionStyle(
                for: Node(tag: tag),
                originatingStyle: [:],
                inheriting: parent
            )
            #expect(highlight.colors(currentColor: normal)?.foreground == nil)
            #expect(highlight.colors(currentColor: normal)?.background == SIMD4<Float>.zero)
        }
    }

    @Test func customHighlightSelectorParsingAndCascade() {
        #expect(ElementSelector.pseudoElementName("::highlight(accent)") == "highlight(accent)")
        #expect(ElementSelector.pseudoElementName("::highlight(CaseKey)") == "highlight(CaseKey)")
        #expect(ElementSelector.pseudoElementName("::highlight( accent )") == "highlight(accent)")
        #expect(ElementSelector.serialized("p::highlight(accent)") == "p::highlight(accent)")
        #expect(ElementSelector.serialized("p::highlight(CaseKey)") == "p::highlight(CaseKey)")
        #expect(StyleSheet.supports("selector(::highlight(accent))"))
        #expect(StyleSheet.supports("selector(p::highlight(match-1))"))

        let invalid = [
            "::highlight", "::highlight()", "::highlight(   )", "::highlight(123)",
            "::highlight(a b)", "::highlight(\"a\")", "::highlight(initial)", "::highlight(inherit)",
            "::highlight(unset)", "::highlight(revert)", "::highlight(revert-layer)", "::highlight(default)",
            ":highlight(accent)", "::highlight(accent):hover", "::highlight(accent) span",
        ]
        for selector in invalid {
            #expect(ElementSelector.pseudoElementName(selector) == nil, "\(selector)")
            #expect(!StyleSheet.supports("selector(\(selector))"), "\(selector)")
        }
        #expect(ElementSelector.pseudoElementName("::highlight(accent) ") == nil)

        let parent = Node(tag: "p")
        let child = Node(tag: "em")
        parent.append(child)
        let sheet = StyleSheet(
            """
            p::highlight(Hit) { color: red; width: 40px !important; --bg: gold }
            p::highlight(hit) { background-color: var(--bg, cyan) }
            p::highlight(colorOnly) { color: green; padding: 12px }
            em::highlight(colorOnly) { color: blue }
            """,
            viewportWidth: 320
        )
        let normal = SIMD4<Float>(0, 0, 0, 1)
        let upper = sheet.highlightStyle(named: "Hit", for: parent, originatingStyle: [:])
        let lower = sheet.highlightStyle(named: "hit", for: parent, originatingStyle: [:])
        let missing = sheet.highlightStyle(named: "absent", for: parent, originatingStyle: [:])
        let colorOnly = sheet.highlightStyle(named: "colorOnly", for: parent, originatingStyle: [:])
        let inherited = sheet.highlightStyle(
            named: "colorOnly",
            for: child,
            originatingStyle: [:],
            inheriting: colorOnly
        )

        #expect(sheet.hasHighlightStyle(named: "Hit"))
        #expect(sheet.hasHighlightStyle(named: "hit"))
        #expect(!sheet.hasHighlightStyle(named: "absent"))
        #expect(upper.colors(currentColor: normal)?.foreground == parseColor("red"))
        #expect(upper.colors(currentColor: normal)?.background == SIMD4<Float>.zero)
        #expect(lower.colors(currentColor: normal)?.foreground == nil)
        #expect(lower.colors(currentColor: normal)?.background == parseColor("cyan"))
        #expect(missing.colors(currentColor: normal) == nil)
        #expect(colorOnly.colors(currentColor: normal)?.foreground == parseColor("green"))
        #expect(colorOnly.colors(currentColor: normal)?.background == SIMD4<Float>.zero)
        #expect(inherited.colors(currentColor: normal)?.foreground == parseColor("blue"))
        #expect(inherited.colors(currentColor: normal)?.background == SIMD4<Float>.zero)
    }
}
