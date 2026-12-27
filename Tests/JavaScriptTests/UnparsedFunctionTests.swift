import Foundation
import Testing

@testable import JavaScript

/// The parser checks a function without keeping its tree, and builds the tree for the first call.
@Suite("Functions parsed for their first call")
struct UnparsedFunctionTests {
    private func evaluate(_ source: String) throws -> String {
        try JSContext().evaluate(source).description
    }

    @Test(
        "a function that is never called still has its early errors",
        arguments: [
            "let a; let a", "return => 1", "break", "'use strict'; with (a) {}", "'use strict'; 010",
            "let [a] = 1, a", "a: a: ;", "super()", "new.target = 1", "[1] = a", "({ a: 1 } = b)",
            "({ a() {} } = b)", "({ get a() {} } = b)", "[...a, b] = c", "({ ...{ a } } = b)", "[f()] = a",
            "'use strict'; [eval] = a", "({ a = 1 })", "for (let of a) ;", "a ?? b || c", "-a ** b",
            "/(/", "`${a", "`\\u{110000}`", "class A { constructor() {} constructor() {} }",
            "class A { #a; b() { return this.#c } }", "class A extends B { a() { super() } }",
            "class A { x = arguments }", "try {}", "switch (a) { case 1: using b = c }",
            "delete a?.#b", "const a", "for (const [a];;) ;", "(a, a) => 1", "async () => { (await) => 1 }",
            "function* g() { function yield() {} yield => 1 }", "({ get a(b) {} })", "({ set a(...b) {} })",
            "import.meta", "let let = 1", "let a; if (b) function c() {} let a",
            "if (a) function b() {} else function c() {} let d; { var d }",
        ]
    )
    func earlyErrors(_ body: String) throws {
        for source in [
            "function f() { \(body) }", "var f = { f(b = () => { \(body) }) {} }",
            "function f() { return () => { function g() { \(body) } } }",
        ] {
            #expect(throws: (any Error).self, "\(source)") { try JSContext().checkSyntax(source) }
        }
    }

    @Test("the check accepts what patterns and names allow")
    func validSyntax() throws {
        let body = """
            [a, , b.c, ...[d]] = e; ({ a, b: [c] = 1, d: e.f = 2, ...g } = h); [(a), (b.c)] = d;
            for ([a, { b = 1 }] of c) ; for (var { a = 1 } of b) ; for (let i = 0, { j } = i;;) ;
            for (var x = 1 in y) ; for (async in a) ; let async; async = 1; a: b: for (;;) continue a;
            try { a } catch (a) { var a } try {} catch { } { function g() {} } var g;
            (a, b = c, { d }) => a; ({ get: 1, set, async, static: 2 }); a?.[0]?.(b).c; delete a.b;
            if (a) function k() {} else ; switch (a) { default: let b; case 1: { using c = null } }
            """
        try JSContext().checkSyntax("function f() { \(body) }")
        #expect(throws: (any Error).self) { try JSContext().checkSyntax("function f() { \(body) @ }") }
    }

    @Test("a function keeps its text, name, length and prototype before and after the first call")
    func properties() throws {
        let source = """
            const o = { m(a, b = 1, c) { return a }, get g() { return 1 }, async *[ 'k' ]() {}, a: (x,y) => x };
            function /* a */ f (a, b) { 'é😀'; return a + b } // b
            class C { constructor(a) { this.a = a } static s() {} }
            const all = [f, o.m, o.a, o.k, C, C.s, Object.getOwnPropertyDescriptor(o, 'g').get];
            const show = f => [f.name, f.length, f.toString(), typeof f.prototype].join();
            const before = all.map(show).join('|');
            f(1); o.m(); o.a(); o.k().next(); new C(1); C.s(); o.g;
            [before === all.map(show).join('|'), before].join('|')
            """
        let expected = [
            "true", "f,2,function /* a */ f (a, b) { 'é😀'; return a + b },object",
            "m,1,m(a, b = 1, c) { return a },undefined", "a,2,(x,y) => x,undefined",
            "k,0,async *[ 'k' ]() {},object",
            "C,1,class C { constructor(a) { this.a = a } static s() {} },object", "s,0,s() {},undefined",
            "get g,0,get g() { return 1 },undefined",
        ]
        #expect(try evaluate(source) == expected.joined(separator: "|"))
    }

    @Test("errors and calls of a function parsed late have the positions of the source")
    func positions() throws {
        let context = JSContext()
        context.enableSourceTracking()
        let source = """
            function outer() {
              /* é */ const inner = () => { throw new Error('x') };
              return inner();
            }
            try { outer() } catch (e) { e.stack }
            """
        let stack = try context.evaluate(source, sourceName: "test").description
        let calls = ["at inner (test:2:33)", "at outer (test:3:10)", "at test:5:7"]
        #expect(stack == "Error: x\n    " + calls.joined(separator: "\n    "))
    }

    @Test(
        "arrow functions share the function around them",
        arguments: [
            ("function f() { return () => () => arguments[0] } f(7)()()", "7"),
            ("function f() { return (a = () => arguments[1]) => a() } f(1, 8)()", "8"),
            ("({ v: 3, m() { return () => () => this.v } }).m()()()", "3"),
            ("function f() { return () => () => new.target === f } new f()()()", "true"),
            (
                "class A { m() { return 4 } } class B extends A { m() { return () => () => super.m() } } new B().m()()()",
                "4"
            ),
            (
                "class A { constructor(a) { this.a = a } } class B extends A { constructor() { (() => (() => super(6))())() } } new B().a",
                "6"
            ),
            ("function f(a) { return () => b => eval('a + b') } f(1)()(2)", "3"),
            ("function f() { return () => { eval('var x = 5'); return () => x } } f()()()", "5"),
            ("function f(a) { arguments[0] = 9; return (() => a)() } f(1)", "9"),
        ]
    )
    func arrows(_ source: String, _ result: String) throws {
        #expect(try evaluate(source) == result)
    }

    @Test(
        "names that only an uncalled function mentions reach it later",
        arguments: [
            ("function f() { let a = 1; const g = () => a; a = 2; return g } f()()", "2"),
            ("function f(a, g = () => a) { var a = 5; return g() } f(3)", "3"),
            ("var b = 1; function f(g = () => b) { var b = 2; return g() } f()", "1"),
            ("function f() { { function g() { return 1 } } return () => () => g() } f()()()", "1"),
            (
                "function f() { const r = []; for (let i = 0; i < 3; i++) r.push(() => i); return r.map(g => g()) } f().join()",
                "0,1,2"
            ),
            ("function f() { try { throw 1 } catch ({ length: a = 4 }) { return () => a } } f()()", "4"),
            ("const f = function g(n) { return () => n ? g(n - 1)() : typeof g }; f(2)()", "function"),
            ("function f(v) { switch (v) { case 1: let a = 6; return () => () => a } } f(1)()()", "6"),
            ("function f() { return class A { static n() { return () => A.name } } } f().n()()", "A"),
            ("function f(o) { with (o) { return () => a } } f({ a: 2 })()", "2"),
            (
                "function f() { if (0) function a() {} else function b() {} } function g() { return 1 } typeof f + g()",
                "function1"
            ),
            ("function f() { if (1) function a() {} let a = 2; return a } f()", "2"),
            ("function f() { let a = 3; return () => { if (0) function b() {} return a } } f()()", "3"),
            ("function f(a) { return () => { { let a = 1 } return a } } f(4)()", "4"),
            ("function f(a) { return () => { a; { let a = 1; return () => a } } } f(4)()()", "1"),
            ("function f(a) { return (b = a) => { var a = 1; return b + a } } f(4)()", "5"),
            ("function f(a) { return () => { (a, b); (a, 1); return (() => a)() } } var b = 0; f(4)()", "4"),
            (
                "function f(a) { return [function a() { return typeof a }, a] } let [g, h] = f(4); g() + h",
                "function4"
            ),
            (
                "function f() { return { a: () => ({ b } = { b: 3 }), c: () => b }; var b } let o = f(); o.a(); o.c()",
                "3"
            ),
        ]
    )
    func names(_ source: String, _ result: String) throws {
        #expect(try evaluate(source) == result)
    }

    @Test(
        "an export needs a declaration and not only a function that mentions the name",
        arguments: [
            "function f() { return a }", "let b = () => a", "class B { c() { a } }", "{ let a; (() => a) }",
        ]
    )
    func undeclaredExports(_ source: String) throws {
        func parse(_ source: String) throws {
            _ = try JSContext().parseModule(source, sourceName: "test", importMeta: JSObject())
        }
        #expect(throws: (any Error).self) { try parse("export { a }; \(source)") }
        try parse("export { a }; \(source); var a")
    }

    @Test("each function keeps its own names and not those of the functions inside, until it has its tree")
    func retainedNames() throws {
        let depth = 20
        let context = JSContext()
        let program = try context.interpreter.parse(
            (0..<depth).map { "function f\($0)() { a\($0); b\($0); a\($0); " }.joined()
                + String(repeating: "}", count: depth) + "f0"
        )
        let node = try #require(program.declarations.functions.first)
        weak var source: JSCheckedSource?
        do {
            let function = try #require(node.unparsed)
            #expect(function.source.mentions.count == 2 * depth)
            #expect(function.names.free.count == 2 * depth)
            source = function.source
        }
        #expect(source != nil)
        node.unparsed = nil
        #expect(source == nil)
    }

    @Test("a strict function in sloppy code is strict before and after its first call")
    func strictness() throws {
        let source = """
            function sloppy() {
                function strict() { 'use strict'; return () => this }
                function plain() { return () => typeof this }
                return [strict()() === undefined, plain()(), (function () { return 010 })()].join();
            }
            sloppy()
            """
        #expect(try evaluate(source) == "true,object,8")
        #expect(throws: (any Error).self) {
            try JSContext().checkSyntax(
                "function f() { function g() { 'use strict'; function h() { 010 } } }"
            )
        }
        try JSContext().checkSyntax("function f() { function g() { 'use strict' } 010 }")
    }

    @Test("functions nested in private code use the names of their class")
    func privateNames() throws {
        let source = """
            class A {
                #a = 1;
                static #b(x) { return x.#a }
                m() { return () => { class B { #a = 2; n(o) { return () => #a in o } } return [A.#b(this), new B().n(this)()] } }
            }
            new A().m()().join()
            """
        #expect(try evaluate(source) == "1,false")
    }

    @Test(
        "every kind of function runs from its late tree",
        arguments: [
            ("function* g(n) { yield* [n, n + 1]; return () => n } [...g(1)].join()", "1,2"),
            (
                "function f(n) { let a = n; return () => { for (var x of [1, 2]) a += x; return a } } f(1)()",
                "4"
            ),
            ("const o = { set v(x) { this.w = x * 2 }, get v() { return this.w } }; o.v = 4; o.v", "8"),
            ("(function () { return (() => (function () { return 3 })())() })()", "3"),
            ("!function () { globalThis.z = (a => a + 1)(1) }(); z", "2"),
            ("new Function('a', 'return () => a + 1')(1)()", "2"),
            ("(0, eval)('(function () { return () => 5 })')()()", "5"),
            ("for (var f = () => { return 1 in [1, 2] }, i = 0; i < 1; i++) ; f()", "true"),
            ("function f() { return /a[/]b/g.source + `x${(() => `y${1}`)()}` } f()", "a[/]bxy1"),
        ]
    )
    func kinds(_ source: String, _ result: String) throws {
        #expect(try evaluate(source) == result)
    }

    @Test("async functions run from their late trees")
    func asynchronous() throws {
        let context = JSContext()
        let source = """
            var log = [];
            async function f(n) { const g = async () => { await null; return n }; log.push(await g()) }
            async function* h() { yield await 2 }
            f(1); (async () => { for await (const x of h()) log.push(x) })();
            """
        try context.evaluate(source)
        _ = try context.performMicrotaskCheckpoint()
        #expect(try context.evaluate("log.sort().join()").description == "1,2")
    }

    @Test("the time to parse nested functions grows with their text and not with their depth")
    func deepNesting() throws {
        let filler = String(repeating: "x = [1, 2, { a: b }];", count: 40)
        func time(_ depth: Int, _ pieces: Int) throws -> Duration {
            let body = String(repeating: filler, count: pieces / depth)
            let source =
                String(repeating: "function f() { \(body)", count: depth)
                + String(repeating: "}", count: depth)
            let context = JSContext()
            return try (0..<3).map { _ in try ContinuousClock().measure { try context.checkSyntax(source) } }
                .min() ?? .zero
        }
        let flat = try time(1, 24)
        let nested = try time(12, 24)
        #expect(nested < flat * 3)
        let calls = """
            var n = 0;
            \(String(repeating: "(function () { n++; return function () { return ", count: 4)) 1
            \(String(repeating: "}()})()", count: 4)); n
            """
        #expect(try evaluate(calls) == "4")
    }

    @Test("unparsed nested arrows calling super and functions assigning outer names keep semantics")
    func unparsedSuperAndAssigned() throws {
        let context = JSContext()
        let derived = """
            class Base { constructor(x) { this.x = x; } }
            class Derived extends Base {
                constructor(x) {
                    const make = () => () => super(x);
                    make()();
                    this.y = x + 1;
                }
            }
            const d = new Derived(41);
            d.x === 41 && d.y === 42
            """
        #expect(try context.evaluate(derived).description == "true")

        let assigned = """
            function outer() {
                let count = 0;
                function inc() { count += 1; return count; }
                inc();
                inc();
                return count;
            }
            outer()
            """
        #expect(try context.evaluate(assigned).description == "2")

        let disposeOrder = """
            const log = [];
            async function f() {
                using a = { [Symbol.dispose]() { log.push("a"); } };
                using b = null;
                if (false) {
                    await using c = null;
                }
            }
            const p = f();
            Promise.resolve().then(() => log.push("microtask"));
            p.then(() => { log.push("done"); });
            """
        try context.evaluate(disposeOrder)
        _ = try context.performMicrotaskCheckpoint()
        #expect(try context.evaluate("log.join()").description == "a,microtask,done")
    }

    @Test("await wraps foreign-realm promises instead of attaching a coroutine to them")
    func crossRealmAwait() throws {
        let first = JSContext()
        let second = JSContext()
        let foreign = try second.evaluate("Promise.resolve(7)")
        first.setGlobal("foreign", value: foreign)
        if case .object(let foreignPromise) = foreign,
            case .object(let firstCtor) = try first.evaluate("Promise")
        {
            foreignPromise["constructor"] = .object(firstCtor)
        }
        let script = """
            let result = 0;
            (async () => { result = await foreign; })();
            """
        try first.evaluate(script)
        _ = try first.performMicrotaskCheckpoint()
        #expect(try first.evaluate("result").description == "7")

        // Pending foreign-realm promise whose constructor matches first.Promise must NOT attach first's coroutine.
        let expiring = JSContext()
        let pending = try second.evaluate("let resolvePending; new Promise(r => { resolvePending = r; })")
        expiring.setGlobal("pending", value: pending)
        if case .object(let pendingPromise) = pending,
            case .object(let expiringCtor) = try expiring.evaluate("Promise")
        {
            pendingPromise["constructor"] = .object(expiringCtor)
        }
        try expiring.evaluate("(async () => { await pending; })()")
        expiring.invalidate()
        _ = try second.evaluate("resolvePending(99)")
        _ = try second.performMicrotaskCheckpoint()
    }

    @Test(
        "integer-ID analysis preserves long/non-ASCII captures, formal-body scopes, and assembler deduplication"
    )
    func internedNamesAndAssemblerEdgeCases() throws {
        // Long (>16 ASCII), non-ASCII, repeated mentions, and own-name shadowing inside unparsed inner functions.
        let longAndUnicode = """
            function outer() {
                let veryLongIdentifierName = 10;
                let caf\u{00E9}Value = 3;
                const inner = function inner() {
                    veryLongIdentifierName += 2;
                    caf\u{00E9}Value += 4;
                    return [typeof inner, veryLongIdentifierName, caf\u{00E9}Value].join();
                };
                return inner();
            }
            outer()
            """
        #expect(try evaluate(longAndUnicode) == "function,12,7")

        // Parameter expression with merged scope vs separated body scope.
        let formalScopes = """
            function merged(a, b = () => a) {
                var c = 5;
                return () => b() + c;
            }
            function separated(a, b = () => a) {
                var a = 9;
                return [b(), (() => a)()].join();
            }
            [merged(2)(), separated(1)].join('|')
            """
        #expect(try evaluate(formalScopes) == "7|1,9")

        // Cross JSBytecodeAssembler.searchLimit (12) for both property names and string constants,
        // including long ASCII, non-ASCII, and empty strings.
        let manyNamesAndStrings = """
            const obj = {
                a0: 's0', a1: 's1', a2: 's2', a3: 's3', a4: 's4', a5: 's5',
                a6: 's6', a7: 's7', a8: 's8', a9: 's9', a10: 's10', a11: 's11',
                veryLongPropertyName: 'longConstValue01234', 'caf\u{00E9}': 'caf\u{00E9}Const', '': 'emptyKey'
            };
            function read(o) {
                return [
                    o.a0, o.a1, o.a2, o.a3, o.a4, o.a5,
                    o.a6, o.a7, o.a8, o.a9, o.a10, o.a11,
                    o.veryLongPropertyName, o['caf\u{00E9}'], o[''],
                    o.a0, o.veryLongPropertyName, o['caf\u{00E9}'], o[''],
                    's0', 'longConstValue01234', 'caf\u{00E9}Const', ''
                ].join(',');
            }
            read(obj)
            """
        let expected =
            "s0,s1,s2,s3,s4,s5,s6,s7,s8,s9,s10,s11,longConstValue01234,caf\u{00E9}Const,emptyKey,"
            + "s0,longConstValue01234,caf\u{00E9}Const,emptyKey,s0,longConstValue01234,caf\u{00E9}Const,"
        #expect(try evaluate(manyNamesAndStrings) == expected)
    }
}
