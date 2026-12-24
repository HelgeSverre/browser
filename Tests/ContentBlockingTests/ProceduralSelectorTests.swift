import Testing

@testable import ContentBlocking

@Suite("Procedural selectors") struct ProceduralSelectorTests {
    /// A short form of the steps, to compare.
    private func describe(_ selector: ProceduralSelector?) -> String? {
        guard let selector else { return nil }
        var parts = selector.steps.map { step -> String in
            switch step {
            case .css(let text): "[\(text)]"
            case .hasText: "text"
            case .minimumTextLength(let length): "length \(length)"
            case .matchesAttribute: "attribute"
            case .matchesStyle(let property, _, let pseudo):
                "style \(property)\(pseudo.map { " " + $0 } ?? "")"
            case .matchesPath: "path"
            case .ancestor(let count): "up \(count)"
            case .closestAncestor(let text): "up to \(text)"
            case .contains(let inner): "has(\(describe(inner) ?? ""))"
            case .excludes(let inner): "not(\(describe(inner) ?? ""))"
            }
        }
        switch selector.action {
        case .hide: break
        case .remove: parts.append("remove")
        case .removeAttributes: parts.append("remove attributes")
        case .removeClasses: parts.append("remove classes")
        }
        return parts.joined(separator: ", ")
    }

    @Test(arguments: [
        (".a:has-text(x)", "[.a], text"),
        (".a:has-text(Don't (really) stop) > b", "[.a], text, [ > b]"),
        (#".a:has-text(/\) [)] ,/i):upward(3)"#, "[.a], text, up 3"),
        (".a:has(> b:has-text(it's)):not(.c)", "[.a], has([> b], text), [:not(.c)]"),
        (#"a[title=":has-text("]:upward(div[x=")"])"#, #"[a[title=":has-text("]], up to div[x=")"]"#),
        (":matches-path(/^\\/x/) .a", "path, [ .a]"),
        (".a:not(:has-text(x))", "[.a], not(text)"),
        (".a:xpath(../..)", "[.a], up 2"),
        ("a:matches-css-before(content: /x/)", "[a], style content before"),
        ("a:watch-attr(b):min-text-length(4)", "[a], length 4"),
        (".a:remove()", "[.a], remove"),
        ("a:remove-attr(/^on/)", "[a], remove attributes"),
        ("a:has-text(x):remove-class(b)", "[a], text, remove classes"),
    ])
    func steps(text: String, expected: String) {
        #expect(describe(ProceduralSelector(text)) == expected)
    }

    @Test(arguments: [
        ".a:has-text(x", ".a:has-text(x), .b", ".a:xpath(//b)", ".a:others()", ".a:upward(0)",
        ".a:has-text(/(/)", ".a:remove():has-text(x)", ".a:is(:has-text(x))", ".a:has-text()",
    ])
    func rejected(text: String) {
        #expect(ProceduralSelector(text) == nil)
    }
}
