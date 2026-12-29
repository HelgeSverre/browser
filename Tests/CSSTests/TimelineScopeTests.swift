import Testing

@testable import CSS
@testable import DOM

struct TimelineScopeTests {
    @Test func scopeValues() {
        for (input, expected) in [("NONE", "none"), ("All", "all"), ("--A ,--a", "--A, --a")] {
            #expect(CSSPropertyValue.normalized(input, for: "timeline-scope") == expected)
        }
        for invalid in [
            "--", "name", "--a --b", "--a,", ",--a", "--a,,--b", "all,--a", "--a,none", "--a,--a",
        ] {
            #expect(CSSPropertyValue.normalized(invalid, for: "timeline-scope") == nil, "\(invalid)")
        }
        let sheet = StyleSheet(
            "div { timeline-scope: --A, --b; timeline-scope: --a, all }",
            viewportWidth: 300
        )
        #expect(sheet.style(for: Node(tag: "div"))["timeline-scope"] == "--A, --b")
    }
}
