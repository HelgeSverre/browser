import Testing

@testable import JavaScript

@Suite("RegExp program cache and lazy literal compilation")
struct RegExpCacheTests {
    @Test("repeated new RegExp, canonical flags, and literals across sites reuse compiled programs")
    func reusesCompiledPrograms() throws {
        let context = JSContext()
        let cache = context.interpreter.regExpIntrinsics.programCache

        #expect(
            try context.evaluate(
                """
                const a = new RegExp("(?<word>[a-z]+)-(\\\\d+)", "gi");
                const b = new RegExp("(?<word>[a-z]+)-(\\\\d+)", "ig");
                const c = () => /(?<word>[a-z]+)-(\\d+)/gi;
                const d = () => /(?<word>[a-z]+)-(\\d+)/ig;
                const r1 = a.exec("alpha-12 beta-34");
                const r2 = b.exec("gamma-56");
                const r3 = c().exec("delta-78");
                const r4 = d().exec("epsilon-90");
                a.lastIndex === 8 && b.lastIndex === 8 &&
                    r1.groups.word === "alpha" && r2.groups.word === "gamma" &&
                    r3.groups.word === "delta" && r4.groups.word === "epsilon" &&
                    c() !== c()
                """
            ).description == "true"
        )

        #expect(cache.count == 1)
        #expect(cache.missCount == 1)
        #expect(cache.hitCount == 3)
        #expect(cache.totalBytes > 0)

        let cachedProgram = try context.interpreter.compileRegExp("(?<word>[a-z]+)-(\\d+)", "gi")
        let sameProgram = try context.interpreter.compileRegExp("(?<word>[a-z]+)-(\\d+)", "ig")
        #expect(cachedProgram === sameProgram)
        let shapeBefore = context.interpreter.regExpIntrinsics.groupsShape(
            of: cachedProgram,
            in: context.interpreter.realm.shapes
        )
        #expect(shapeBefore != nil)
        let shapeAfter = context.interpreter.regExpIntrinsics.groupsShape(
            of: sameProgram,
            in: context.interpreter.realm.shapes
        )
        #expect(shapeAfter === shapeBefore)

        // Structured clone reconstruction reuses the receiving interpreter's cache.
        let payload = try context.serializeStructuredClone(
            try context.evaluate("new RegExp('(?<word>[a-z]+)-(\\\\d+)', 'gi')")
        )
        let hitsBeforeClone = cache.hitCount
        let missesBeforeClone = cache.missCount
        _ = try context.reconstructStructuredClone(payload)
        #expect(cache.hitCount == hitsBeforeClone + 1)
        #expect(cache.missCount == missesBeforeClone)
    }

    @Test("literals compile lazily on first execution including fused string match")
    func compilesLiteralsLazily() throws {
        let context = JSContext()
        let cache = context.interpreter.regExpIntrinsics.programCache

        // Unexecuted branches in called functions do not compile their literals.
        #expect(
            try context.evaluate(
                """
                function choose(take) {
                    if (take) {
                        return /(?<k>[a-z]+)=(\\d+)/i;
                    }
                    return null;
                }
                function checkMatch(take) {
                    if (take) {
                        return "item=42".match(/([a-z]+)=(\\d+)/);
                    }
                    return null;
                }
                choose(false) === null && checkMatch(false) === null
                """
            ).description == "true"
        )
        #expect(cache.count == 0)
        #expect(cache.missCount == 0)

        // First execution compiles each literal once.
        #expect(
            try context.evaluate(
                """
                const first = choose(true);
                const second = choose(true);
                const matched = checkMatch(true);
                first !== second &&
                    first.exec("foo=7").groups.k === "foo" &&
                    matched[1] === "item" && matched[2] === "42"
                """
            ).description == "true"
        )
        #expect(cache.count == 2)
        #expect(cache.missCount == 2)

        // Repeated calls reuse the compiled program attached to the literal state.
        let hitsAfterFirst = cache.hitCount
        #expect(
            try context.evaluate(
                """
                choose(true).test("bar=9") && checkMatch(true)[0] === "item=42"
                """
            ).description == "true"
        )
        #expect(cache.hitCount == hitsAfterFirst)
        #expect(cache.missCount == 2)
    }

    @Test("cache bounds entries and bytes with LRU eviction")
    func enforcesEntryAndByteBounds() throws {
        let entryCache = JSRegExpProgramCache(maximumEntries: 3, maximumBytes: 1024 * 1024)
        let limits = JSExecutionLimits()

        func key(_ source: String) -> JSRegExpProgramCache.Key {
            JSRegExpProgramCache.Key(
                source: JSString(source),
                flags: [],
                maximumSourceLength: limits.maximumSourceLength,
                maximumTokens: limits.maximumTokens
            )
        }

        let p1 = try JSRegExpProgram(source: "alpha", flags: [], limits: limits)
        let p2 = try JSRegExpProgram(source: "bravo", flags: [], limits: limits)
        let p3 = try JSRegExpProgram(source: "charlie", flags: [], limits: limits)
        let p4 = try JSRegExpProgram(source: "delta", flags: [], limits: limits)

        entryCache.insert(key("alpha"), program: p1)
        entryCache.insert(key("bravo"), program: p2)
        entryCache.insert(key("charlie"), program: p3)
        // Touch p1 so p2 becomes least-recently-used.
        #expect(entryCache.get(key("alpha")) === p1)
        entryCache.insert(key("delta"), program: p4)

        #expect(entryCache.count == 3)
        #expect(entryCache.evictionCount == 1)
        #expect(entryCache.get(key("alpha")) === p1)
        #expect(entryCache.get(key("bravo")) == nil)
        #expect(entryCache.get(key("charlie")) === p3)
        #expect(entryCache.get(key("delta")) === p4)

        // Byte cap prevents storing oversized programs without evicting existing entries.
        let byteCap = p1.estimatedByteSize + 5 + 64
        let byteCache = JSRegExpProgramCache(maximumEntries: 16, maximumBytes: byteCap)
        byteCache.insert(key("alpha"), program: p1)
        let large = try JSRegExpProgram(
            source: JSString(String(repeating: "x", count: 200)),
            flags: [],
            limits: limits
        )
        byteCache.insert(key(String(repeating: "x", count: 200)), program: large)
        #expect(byteCache.count == 1)
        #expect(byteCache.totalBytes <= byteCap)
        #expect(byteCache.get(key("alpha")) === p1)

        // Default interpreter cache caps growth under many distinct patterns.
        let context = JSContext()
        let cache = context.interpreter.regExpIntrinsics.programCache
        #expect(
            try context.evaluate(
                """
                let ok = 0;
                for (let i = 0; i < 400; i++) {
                    if (new RegExp("pat_" + i + "_(\\\\d+)").test("pat_" + i + "_9")) ok++;
                }
                ok === 400
                """
            ).description == "true"
        )
        #expect(cache.count <= JSRegExpProgramCache.defaultMaximumEntries)
        #expect(cache.totalBytes <= JSRegExpProgramCache.defaultMaximumBytes)
        #expect(cache.evictionCount > 0)
    }

    @Test("cache is isolated per context and cleared on close")
    func isolatesAndClearsAcrossContexts() throws {
        let first = JSContext()
        let second = JSContext()
        let firstCache = first.interpreter.regExpIntrinsics.programCache
        let secondCache = second.interpreter.regExpIntrinsics.programCache

        #expect(try first.evaluate("/(?<id>[a-z]+)/v.test('abc')").description == "true")
        #expect(firstCache.count == 1)
        #expect(secondCache.count == 0)

        #expect(try second.evaluate("/(?<id>[a-z]+)/v.test('xyz')").description == "true")
        #expect(secondCache.count == 1)

        first.invalidate()
        #expect(firstCache.count == 0)
        #expect(firstCache.totalBytes == 0)
        #expect(secondCache.count == 1)

        // Limits are enforced per interpreter even for lazily compiled literals.
        let captureLimited = JSContext(limits: .init(maximumTokens: 16))
        let manyGroups = String(repeating: "()", count: 17)
        #expect(throws: JSError.budgetExceeded("regular expression has too many capture groups")) {
            try captureLimited.evaluate("let f = () => /\(manyGroups)/; f()")
        }
        // An unexecuted branch defers compilation (and its group-count limit check) until run.
        #expect(
            try captureLimited.evaluate("let g = r => r ? /\(manyGroups)/ : 1; g(0)")
                .description == "1"
        )
    }

    @Test(
        "early syntax errors are reported at parse time even inside unexecuted branches",
        arguments: [
            "function f(x) { if (x) return /[/; }",
            "'use strict'; function f(x) { if (x) return /(?<a>x)\\k<b>/u; }",
            "function f(x) { if (x) return /(?<a>x)\\k<b>/; }",
            "'use strict'; function f(x) { if (x) return /\\p{NotAProperty}/u; }",
            "function f(x) { if (x) return /[[a-z]--[0-9]/v; }",
            "function f(x) { if (x) return /(?<a>x)(?<a>y)/; }",
            "function f(x) { if (x) return /abc/uv; }",
            "function f(x) { if (x) return /abc/gg; }",
        ]
    )
    func reportsEarlySyntaxErrors(source: String) throws {
        let context = JSContext()
        do {
            _ = try context.evaluate(source)
            Issue.record("Expected early SyntaxError for: \(source)")
        } catch JSError.syntax {
            // Expected parse-time syntax error.
        }
    }

    @Test(
        "valid forward and branch-disjoint named backreferences, unicode sets, and case folding still match"
    )
    func preservesUnicodeSetsCaseFoldingAndNamedBackreferences() throws {
        let context = JSContext()
        #expect(
            try context.evaluate(
                """
                const forward = /\\k<tag>:(?<tag>[a-z]+)/i;
                const branch = /((?<x>a)|(?<x>b))-\\k<x>/;
                const vset = /^[[a-z]--[aeiou]]+$/v;
                const ufold = /\\u{212a}/iu;
                forward.exec("AB:ab")[1] === "ab" &&
                    branch.exec("b-b").groups.x === "b" &&
                    vset.test("bcdf") && !vset.test("abc") &&
                    ufold.test("k")
                """
            ).description == "true"
        )
    }
}
