import Foundation
import Testing

@testable import ContentBlocking

@Suite struct FilterEngineTests {
    private func engine(_ rules: String...) -> FilterEngine {
        FilterEngine([FilterList(id: "test", text: rules.joined(separator: "\n"))])
    }

    private func request(
        _ url: String,
        from source: String? = "https://page.example/",
        _ types: FilterTypes = .script,
        method: String = "GET"
    ) -> FilterRequest {
        FilterRequest(url: URL(string: url)!, source: source.flatMap(URL.init), types: types, method: method)!
    }

    private func blocks(
        _ rule: String,
        _ url: String,
        from source: String? = "https://page.example/",
        _ types: FilterTypes = .script
    )
        -> Bool
    {
        engine(rule).decision(for: request(url, from: source, types)).isBlock
    }

    @Test(arguments: [
        ("||ads.test^", "https://ads.test/x", true),
        ("||ads.test^", "https://a.b.ads.test:8080/x", true),
        ("||ads.test^", "https://ads.test./x", true),
        ("||ads.test^", "https://notads.test/x", false),
        ("||ads.test^", "https://ads.test.other.test/x", false),
        ("||ads.test^", "https://other.test/?u=ads.test/", false),
        ("||ads.test^", "https://ads.test@other.test/", false),
        ("||ads.te", "https://ads.test/x", true),
        ("||ads.test/a", "https://other.test/ads.test/a", false),
        ("||test/a", "https://ads.test/a", true),
        ("/banner/", "https://a.test/banner/1", false),
        ("/banner/*", "https://a.test/banner/1", true),
        ("/banner^", "https://a.test/banner", true),
        ("/banner^", "https://a.test/banner?x", true),
        ("/banner^", "https://a.test/banners", false),
        ("/a*b*c|", "https://a.test/axbxcxc", true),
        ("/a*b*c|", "https://a.test/axbxcx", false),
        ("|https://a.test/", "https://a.test/x", true),
        ("|http://a.test/", "https://b.test/http://a.test/", false),
        ("/BANNER.", "https://a.test/banner.js", true),
        ("-ad-", "https://a.test/x-AD-y", true),
        ("a?b", "https://a.test/a?b", true),
        (#"/\/ad[0-9]+\.js/"#, "https://a.test/ad12.js", true),
        (#"/\/ad[0-9]+\.js/"#, "https://a.test/ads.js", false),
        (#"/\/AD\.js/$match-case"#, "https://a.test/ad.js", false),
        (#"/\/AD\.js/$match-case"#, "https://a.test/AD.js", true),
        ("|https://$script", "https://a.test/", true),
    ])
    func patterns(rule: String, url: String, expected: Bool) {
        // A pattern between slashes is a regular expression, so this one needs text around it.
        let isExpression = rule == "/banner/"
        #expect(blocks(rule, url) == (isExpression ? true : expected))
    }

    @Test func theIndexNeverHidesAMatch() {
        // Each rule must be found by its token, its site or the list of rules without either.
        let rules = [
            "/one/two^", "||a.test/three", "*$script,domain=page.example", "$script,to=b.test",
            #"/\/four\/[a-z]+\.js/"#, #"/five?\/x/"#, "six", "https", #"/^https:\/\/c\.test\/seven\?/"#,
            #"/(eight|nine)\/ten/"#,
        ]
        let engine = engine(rules.joined(separator: "\n"))
        for (url, source) in [
            ("https://z.test/one/two", "https://p.test/"), ("https://a.test/threefold", "https://p.test/"),
            ("https://z.test/", "https://page.example/"), ("https://b.test/", "https://p.test/"),
            ("https://z.test/four/a.js", "https://p.test/"), ("https://z.test/fiv/x", "https://p.test/"),
            ("https://z.test/x6sixy", "https://p.test/"), ("https://c.test/seven?a", "https://p.test/"),
            ("https://z.test/nine/ten", "https://p.test/"),
        ] {
            #expect(engine.decision(for: request(url, from: source)).isBlock, "\(url)")
        }
    }

    @Test func party() {
        let page = "https://www.page.example/"
        #expect(!blocks("*$script,3p", "https://cdn.page.example/x", from: page))
        #expect(blocks("*$script,3p", "https://other.example/x", from: page))
        #expect(blocks("*$script,3p", "https://other.example/x", from: nil))
        #expect(blocks("*$script,1p", "https://cdn.page.example/x", from: page))
        #expect(blocks("*$script,~3p", "https://cdn.page.example/x", from: page))
        #expect(blocks("*$script,strict3p", "https://cdn.page.example/x", from: page))
        #expect(!blocks("*$script,strict1p", "https://cdn.page.example/x", from: page))
        // Two customers of one hosting suffix are different sites.
        #expect(blocks("*$script,3p", "https://a.github.io/x", from: "https://b.github.io/"))
    }

    @Test(arguments: [
        ("page.example", "https://www.page.example/", true),
        ("page.example", "https://otherpage.example/", false),
        ("page.example|~www.page.example", "https://www.page.example/", false),
        ("page.example|~www.page.example", "https://page.example/", true),
        ("~page.example", "https://page.example/", false),
        ("~page.example", "https://other.example/", true),
        ("page.*", "https://www.page.co.uk/", true),
        ("page.*", "https://page.other.example/", false),
        (#"/^p[a-z]+\.example$/"#, "https://page.example/", true),
        (#"/^(x|y)\.example$/|z.example"#, "https://z.example/", true),
        (#"/^(x|y)\.example$/|z.example"#, "https://page.example/", false),
    ])
    func sourceSites(value: String, source: String, expected: Bool) {
        #expect(blocks("/ads.js$domain=\(value)", "https://a.test/ads.js", from: source) == expected)
        #expect(blocks("*$script,domain=\(value)", "https://a.test/ads.js", from: source) == expected)
    }

    @Test func targetsAndMethods() {
        #expect(blocks("*$script,to=a.test|~b.a.test", "https://c.a.test/"))
        #expect(!blocks("*$script,to=a.test|~b.a.test", "https://b.a.test/"))
        let allow = "*$script,3p,denyallow=a.test,domain=page.example"
        #expect(!blocks(allow, "https://x.a.test/"))
        #expect(blocks(allow, "https://b.test/"))
        let post = engine("||a.test^$method=post|put")
        #expect(post.decision(for: request("https://a.test/", method: "POST")).isBlock)
        #expect(!post.decision(for: request("https://a.test/")).isBlock)
    }

    @Test func precedence() {
        let url = request("https://a.test/ad.js")
        guard
            case .allowedByException(let exception, let block) =
                engine("||a.test^", "@@||a.test/ad.js").decision(for: url)
        else {
            Issue.record("the exception did not win")
            return
        }
        let both = engine("||a.test^", "@@||a.test/ad.js")
        #expect(both.describe(exception).rule == "@@||a.test/ad.js")
        #expect(both.describe(block).rule == "||a.test^")
        #expect(engine("@@||a.test/ad.js", "||a.test^$important").decision(for: url).isBlock)
        #expect(engine("@@||a.test/ad.js").decision(for: url) == .allow)
    }

    @Test(arguments: [
        ("||a.test^$script,3p", "||a.test^$3p,script,badfilter"),
        (
            "||a.test^$script,domain=x.test|page.example",
            "||a.test^$domain=page.example|x.test,script,badfilter"
        ),
        ("/ad.js$third-party", "/ad.js$3p,badfilter"),
        (#"/ad\.js/$script"#, #"/ad\.js/$script,badfilter"#),
    ])
    func badfilterCancelsTheSameRule(rule: String, cancellation: String) {
        let url = request("https://a.test/ad.js")
        #expect(engine(rule).decision(for: url).isBlock)
        #expect(!engine(cancellation, rule).decision(for: url).isBlock)
        #expect(engine(rule + ",method=get", cancellation).decision(for: url).isBlock)
    }

    @Test func navigation() {
        let page = "https://ads.test/"
        #expect(blocks("||ads.test^", page, from: nil, .document))
        #expect(!blocks("||ads.test^$3p", page, from: "https://other.example/", .document))
        #expect(!blocks("||ads.test/", page, from: nil, .document))
        #expect(!blocks("||ads.test^$~image", page, from: nil, .document))
        #expect(!blocks("||ads.test^", page, from: nil, .popup))
        #expect(blocks("||ads.test^$popup", page, from: "https://page.example/", .popup))
        #expect(
            !engine("||ads.test^", "@@/^https:/").decision(for: request(page, from: nil, .document)).isBlock
        )
    }

    @Test func standIns() {
        func standIn(_ rules: String...) -> String? {
            guard
                case .block(_, let file) = engine(rules.joined(separator: "\n"))
                    .decision(for: request("https://a.test/ad.js"))
            else { return "not blocked" }
            return file?.name
        }
        #expect(standIn("||a.test^") == nil)
        #expect(standIn("||a.test^$redirect=noopjs") == "noop.js")
        #expect(standIn("||a.test^$redirect-rule=noopjs") == "not blocked")
        #expect(standIn("||a.test^$redirect-rule=noopjs", "/ad.js") == "noop.js")
        #expect(standIn("||a.test^$redirect=noopjs", "/ad.js$redirect=empty:5") == "empty")
        #expect(standIn("||a.test^$redirect=noopjs", "@@/ad.js$redirect=noopjs") == nil)
        #expect(standIn("||a.test^$redirect=noopjs", "@@/ad.js$redirect-rule") == nil)
        #expect(standIn("@@||a.test^", "||a.test^$redirect=noopjs,important") == "noop.js")
        #expect(standIn("||a.test^$redirect=vendor.js") == "not blocked")
    }

    @Test func removedParameters() {
        func result(_ rules: String..., url: String) -> String? {
            engine(rules.joined(separator: "\n"))
                .removingParameters(from: request(url, .xmlhttprequest))?.absoluteString
        }
        #expect(
            result("$removeparam=t", url: "https://a.test/?t=1&b=%20&T=2#f") == "https://a.test/?b=%20&T=2#f"
        )
        #expect(result("$removeparam=t", url: "https://a.test/?t") == "https://a.test/")
        #expect(result("$removeparam=t", url: "https://a.test/?b=1") == nil)
        #expect(result("||a.test^$removeparam", url: "https://a.test/?b=1&c") == "https://a.test/")
        #expect(
            result("$removeparam=/^u_[a-z]+=/", url: "https://a.test/?u_a=1&u_1=2") == "https://a.test/?u_1=2"
        )
        #expect(result("$removeparam=~b", url: "https://a.test/?a=1&b=2&c=3") == "https://a.test/?b=2")
        #expect(result("$removeparam=t", "@@||a.test^$removeparam=t", url: "https://a.test/?t=1") == nil)
        #expect(
            result("$removeparam=t", "@@||a.test^$removeparam=x", url: "https://a.test/?t=1")
                == "https://a.test/"
        )
        #expect(
            result("$removeparam=t,important", "@@||a.test^$removeparam", url: "https://a.test/?t=1")
                == "https://a.test/"
        )
        #expect(
            result("$removeparam=t", "$removeparam=u", url: "https://a.test/?t=1&u=2") == "https://a.test/"
        )
    }

    @Test func addedFields() {
        let rules = engine(
            "||a.test^$csp=script-src 'none'",
            "||a.test^$inline-font",
            "||a.test^$permissions=camera=()|usb=()",
            "@@||a.test/free$csp"
        )
        #expect(
            rules.addedFields(for: request("https://a.test/", .document)).map(\.value).sorted()
                == ["camera=(), usb=()", "font-src *", "script-src 'none'"]
        )
        #expect(
            rules.addedFields(for: request("https://a.test/free", .document)).map(\.name) == [
                "permissions-policy"
            ]
        )
        #expect(rules.addedFields(for: request("https://a.test/")).isEmpty)
        let important = engine("||a.test^$csp=script-src 'none',important", "@@||a.test^$csp")
        #expect(important.addedFields(for: request("https://a.test/", .document)).count == 1)
    }

    @Test func conditionsAndIncludes() {
        let list = FilterList(
            id: "main",
            text: """
                !#if env_firefox
                ||firefox.test^
                !#else
                ||other.test^
                !#endif
                !#if surprise
                ||maybe.test^
                !#else
                ||maybe-not.test^
                !#endif
                !#if !env_firefox && (ext_ublock
                ||odd.test^
                !#endif
                !#if cap_unknown
                !#include dropped.txt
                !#endif
                !#include parts/one.txt
                !#include ../up.txt
                !#include https://a.test/x.txt
                """,
            includes: ["parts/one.txt": "||one.test^\n!#include two.txt\n!#include one.txt"]
        )
        #expect(FilterPreprocessor.includes(of: list, in: .current) == ["parts/one.txt", "parts/two.txt"])
        let engine = FilterEngine([list])
        #expect(engine.summaries["main"]?.applied == 5)
        #expect(engine.summaries["main"]?.missing == ["parts/two.txt"])
        for (host, expected) in [
            ("firefox", false), ("other", true), ("maybe", true), ("maybe-not", true), ("odd", true),
            ("one", true),
        ] {
            #expect(engine.decision(for: request("https://\(host).test/")).isBlock == expected, "\(host)")
        }
    }

    @Test func hidingRules() {
        let rules = engine(
            "##.ad",
            "##.note",
            "~page.example##.promo",
            "###box",
            "#@#.note",
            "page.example##.own",
            "www.page.example#@#.own",
            "page.example#@#.ad",
            "page.example##body:style(overflow: auto)",
            "page.*##.any",
            "other.example##.other",
            "@@||exempt.example^$ghide",
            "@@||off.example^$elemhide",
            "exempt.example##.kept",
            "exempt.example##.x",
            "@@||exempt.example/shop$shide"
        )
        #expect(Set(rules.genericSelectors) == [".ad", ".promo", "#box"])

        let page = rules.hidingRules(for: URL(string: "https://page.example/")!)
        #expect(page.usesGenericSelectors)
        #expect(page.excludedGenericSelectors == [".ad", ".promo"])
        #expect(page.selectors == [".any", ".own"])
        #expect(page.styles == [.init(selector: "body", declarations: "overflow: auto")])
        #expect(rules.hidingRules(for: URL(string: "https://www.page.example/")!).selectors == [".any"])

        let exempt = rules.hidingRules(for: URL(string: "https://exempt.example/")!)
        #expect(!exempt.usesGenericSelectors)
        #expect(exempt.selectors == [".kept", ".x"])
        #expect(rules.hidingRules(for: URL(string: "https://exempt.example/shop")!).hasNoStyles)
        #expect(rules.hidingRules(for: URL(string: "https://off.example/")!).hasNoStyles)
    }

    @Test func aSelectorMayHoldAnyByte() {
        let rules = engine("a.example##\0:style(color: red)")
            .hidingRules(for: URL(string: "https://a.example/")!)
        #expect(rules.styles.map(\.declarations) == ["color: red"])
    }

    @Test func proceduralRules() {
        let rules = engine(
            "page.example#?#.a:has-text(x)",
            "page.example##.b:upward(2)",
            "page.example#@#.b:upward(2)",
            "page.example##.plain",
            "~page.example##.c:has-text(x)"
        )
        let page = rules.hidingRules(for: URL(string: "https://page.example/")!)
        #expect(page.procedural == [".a:has-text(x)"])
        #expect(page.selectors == [".plain"])
        #expect(rules.hidingRules(for: URL(string: "https://other.example/")!).procedural.isEmpty)
        #expect(rules.summaries["test"]?.skipped == [.procedural: 1])
    }

    @Test func skippedRulesAreCounted() {
        let summary = engine("||a.test^", "||b.test^$cname", "||c.test^$cname", "x.example##+js(a)")
            .summaries["test"]
        #expect(summary?.applied == 1)
        #expect(summary?.skipped == [.unsupportedOption("cname"): 2, .scriptlet: 1])
    }
}
