import Testing

@testable import ContentBlocking

@Suite("Scriptlets") struct ScriptletTests {
    @Test(arguments: [
        (#"set, a, b\,c"#, ["set-constant", "a", "b,c"]),
        (#"aopr.js"#, ["abort-on-property-read"]),
        (
            #"rpnt, script, /a\d\,/, '"x, y"'"#,
            ["trusted-replace-node-text", "script", #"/a\d,/"#, #""x, y""#]
        ),
        (#"acs, a, it's, 'b\'c'"#, ["abort-current-script", "a", "it's", "b'c"]),
        ("nowoif, , 1, ,", ["prevent-window-open", "", "1"]),
    ])
    func arguments(text: String, expected: [String]) throws {
        let scriptlet = try #require(Scriptlet(arguments: text))
        #expect(scriptlet.call == expected)
        #expect(Scriptlet(key: scriptlet.key) == scriptlet)
    }

    @Test func trustDecidesWhatAListMayUse() {
        func skipped(_ trust: FilterList.Trust) -> [FilterSkipReason: Int]? {
            let rules = "a.example##+js(set, a, false)\na.example##+js(trusted-set, a, x)"
            return FilterEngine([FilterList(id: "a", text: rules, trust: trust)]).summaries["a"]?.skipped
        }
        #expect(skipped(.none) == [.untrustedScriptlet: 2])
        #expect(skipped(.scriptlets) == [.untrustedScriptlet: 1])
        #expect(skipped(.full) == [:])
    }

    @Test func theLibraryHasEveryName() {
        for name in Scriptlet.names {
            let isDefined = ["'\(name)':", "'\(name)'("].contains(where: ScriptletLibrary.source.contains)
            #expect(isDefined, "\(name)")
        }
    }
}
