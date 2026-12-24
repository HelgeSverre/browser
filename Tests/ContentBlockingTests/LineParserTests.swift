import Foundation
import Testing

@testable import ContentBlocking

@Suite struct LineParserTests {
    private func parse(_ line: String) -> ParsedLine {
        var parser = LineParser()
        return parser.parse(Array(line.utf8)[...])
    }

    private func network(_ line: String) throws -> NetworkRule {
        guard case .network(let rule) = parse(line) else {
            throw Failure(message: "\(line) gave \(parse(line))")
        }
        return rule
    }

    private struct Failure: Error { let message: String }

    @Test(arguments: [
        "! note", "!", "[Adblock Plus 2.0]", "# note", "#", "#### heading", "#ad", "", "   ",
    ])
    func comments(line: String) {
        #expect(parse(line) == .comment)
    }

    @Test(arguments: [
        ("||a.example^", FilterPattern(kind: .host, bytes: Array("a.example".utf8))),
        ("||a.example^*", FilterPattern(kind: .host, bytes: Array("a.example".utf8))),
        ("a.example", FilterPattern(kind: .host, bytes: Array("a.example".utf8))),
        ("||[::1]^", FilterPattern(kind: .host, bytes: Array("[::1]".utf8))),
        ("||a.example", FilterPattern(kind: .text, anchor: .host, bytes: Array("a.example".utf8))),
        (
            "|https://A/|",
            FilterPattern(kind: .text, anchor: .start, endsAtEnd: true, bytes: Array("https://a/".utf8))
        ),
        ("*/ads/*", FilterPattern(kind: .text, bytes: Array("/ads/".utf8))),
        ("/ads/*", FilterPattern(kind: .text, bytes: Array("/ads/".utf8))),
        ("/ad[0-9]/", FilterPattern(kind: .regularExpression, bytes: Array("ad[0-9]".utf8))),
        ("*$script", FilterPattern()),
        ("$script,domain=a.example", FilterPattern()),
        ("||bücher.example^", FilterPattern(kind: .host, bytes: Array("xn--bcher-kva.example".utf8))),
        ("/ø/x", FilterPattern(kind: .text, bytes: Array("/%c3%b8/x".utf8))),
        ("||a.example^ # note", FilterPattern(kind: .host, bytes: Array("a.example".utf8))),
    ])
    func patterns(line: String, expected: FilterPattern) throws {
        #expect(try network(line).pattern == expected)
    }

    @Test func theOptionsStartAtTheDollarThatAKnownOptionFollows() throws {
        #expect(parse(#"||a.example^$doc,ipaddress=/^1\.2$/"#) == .skipped(.unsupportedOption("ipaddress")))
        let rule = try network(#"/^https:\/\/a\.example\/[a-z]{2,4}$/$script,3p"#)
        #expect(rule.pattern.kind == .regularExpression)
        #expect(rule.pattern.bytes.text == #"^https:\/\/a\.example\/[a-z]{2,4}$"#)
        #expect(rule.types == .script)
        #expect(rule.party == .third)
        #expect(try network("/price$100/item").pattern.bytes.text == "/price$100/item")
    }

    @Test func aCommaInsideAValueDoesNotEndIt() throws {
        #expect(
            try network(#"||a.example^$removeparam=/^utm_[a-z]{2,3}=/"#).modifier
                == .removeParameter("/^utm_[a-z]{2,3}=/")
        )
        #expect(
            try network(#"||a.example^$csp=script-src 'self'\, x,frame"#).modifier
                == .contentSecurityPolicy("script-src 'self', x")
        )
    }

    @Test func types() throws {
        let everything = FilterTypes.subresources
        #expect(try network("/ads/x").types == everything)
        #expect(try network("||a.example^").types == everything.union(.document))
        #expect(try network("||a.example/x").types == everything)
        #expect(try network("@@/ads/x").types == everything.union(.document))
        #expect(try network("||a.example^$~image").types == everything.subtracting(.image))
        #expect(try network("||a.example^$script,css,xhr").types == [.script, .stylesheet, .xmlhttprequest])
        #expect(try network("||a.example^$all").types == everything.union([.document, .popup]))
        #expect(
            try network("||a.example^$removeparam=x").types == [.document, .subdocument, .xmlhttprequest]
        )
        #expect(try network("@@||a.example^$ghide").types == .genericHide)
        #expect(try network("||a.example^$csp=x").types == [.document, .subdocument])
    }

    @Test(arguments: [
        ("@@||a.example^$important", FilterSkipReason.invalidOption("important")),
        ("||a.example^$script,script", .invalidOption("script")),
        ("||a.example^$script=x", .invalidOption("script")),
        ("||a.example^$domain=", .invalidOption("domain")),
        ("||a.example^$~domain=b.example", .invalidOption("domain")),
        ("||a.example^$script,surprise", .unknownOption("surprise")),
        ("||a.example^$match-case", .invalidOption("match-case")),
        ("||a.example^$denyallow=b.example", .invalidOption("denyallow")),
        ("||a.example^$csp", .invalidOption("csp")),
        ("||a.example^$csp=report-uri /x", .invalidOption("csp")),
        ("||a.example^$csp=x,image", .invalidOption("type")),
        ("||a.example^$redirect=vendor.js", .missingStandIn("vendor.js")),
        ("||a.example^$cname", .unsupportedOption("cname")),
        ("a b", .invalidPattern),
        ("/(/$domain=/(/", .invalidOption("domain")),
        ("##+js(set, a, b)", .scriptlet),
        ("a.example##+js(surprise)", .scriptlet),
        ("a.example##+js(set, a, false)", .untrustedScriptlet),
        ("##^script", .responseFilter),
        ("a.example#$#body { x: y }", .otherSyntax),
        ("##.a:has(> .b:has-text(x))", .procedural),
        ("a.example##.a:matches-prop(x)", .procedural),
        ("a.example##div:style(background: url(x))", .unsafeStyle),
        ("##div:style(color: red)", .invalidOption("style")),
        ("a.example##div:style( )", .invalidOption("style")),
    ])
    func skippedLines(line: String, reason: FilterSkipReason) {
        #expect(parse(line) == .skipped(reason))
    }

    @Test func spacersAndRedirectPriorities() throws {
        #expect(try network("||a.example^$script,__,1p") == network("||a.example^$1p,script"))
        #expect(
            try network("||a.example^$redirect=noopjs:10").modifier
                == .redirect(name: "noop.js", priority: 10)
        )
        #expect(try network("||a.example^$redirect=noopjs").blocks)
        #expect(try !network("||a.example^$redirect-rule=noopjs").blocks)
    }

    @Test func hostsFiles() {
        #expect(
            parse("0.0.0.0 a.example B.example # note")
                == .hosts([Array("a.example".utf8)[...], Array("b.example".utf8)[...]])
        )
        #expect(parse("127.0.0.1 localhost") == .hosts([]))
        #expect(parse("::1\tip6-localhost") == .hosts([]))
    }

    @Test func cosmeticRules() throws {
        guard case .cosmetic(let rule) = parse("a.example,~b.a.example,c.*#@#.ad > p") else {
            throw Failure(message: "not cosmetic")
        }
        #expect(rule.isException)
        #expect(rule.selector.text == ".ad > p")
        #expect(rule.sites.included.count == 2)
        #expect(rule.sites.excluded.count == 1)

        guard case .cosmetic(let style) = parse("a.example##body:style(overflow: auto !important)") else {
            throw Failure(message: "not cosmetic")
        }
        #expect(style.selector.text == "body")
        #expect(style.action == .style("overflow: auto !important"))

        guard case .cosmetic(let old) = parse(#"a.example#?#div:-abp-has(> .x)"#) else {
            throw Failure(message: "not cosmetic")
        }
        #expect(old.selector.text == "div:has(> .x)")
    }

    /// Nesting has no limit of its own, so it must not use up the stack either.
    @Test(arguments: [":not(", ":upward(", ":has(:has-text(x) "])
    func deeplyNestedSelectorsEnd(function: String) {
        let nested = String(repeating: function, count: 20_000) + "b" + String(repeating: ")", count: 20_000)
        for selector in ["a" + nested, "a" + nested + ":has-text(x)"] {
            _ = FilterEngine([FilterList(id: "a", text: "a.example##" + selector)])
        }
    }

    @Test func metadata() {
        let list = """
            [Adblock Plus 2.0]
            ! Title: Example list
            ! Expires: 4 days (update frequency)
            ! Last modified: 23 Dec 2026 23:18 UTC
            ! Homepage: https://a.example/
            ||a.example^
            ! Title: Not this
            """
        let metadata = FilterListMetadata(Array(list.utf8))
        #expect(metadata.title == "Example list")
        #expect(metadata.homepage == "https://a.example/")
        #expect(metadata.expires == 345_600.0)
        #expect(metadata.modified == Date(timeIntervalSince1970: 1_798_067_880))
    }

    @Test(arguments: [
        ("2026-12-23 21:00 UTC", 1_798_059_600.0), ("Mon, 14 Dec 2026 01:03:37 +0000", 1_797_210_217),
        ("21December2026v1", nil),
    ])
    func dates(text: String, expected: Double?) {
        #expect(FilterListMetadata.date(text) == expected.map(Date.init(timeIntervalSince1970:)))
    }

    @Test(arguments: [
        ("5 days", 432_000.0), ("18 hours", 64_800), ("12", 1_036_800), ("1w", 604_800), ("soon", nil),
    ])
    func intervals(text: String, expected: Double?) {
        #expect(FilterListMetadata.interval(text) == expected)
    }
}
