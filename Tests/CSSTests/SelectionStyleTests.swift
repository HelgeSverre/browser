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
}
