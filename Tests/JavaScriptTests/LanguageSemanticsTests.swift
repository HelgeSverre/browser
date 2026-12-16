import Testing

@testable import JavaScript

@Suite("ECMAScript source validation and embedding semantics")
struct LanguageSemanticsTests {
    @Test("uncaught JavaScript errors are translated at the embedding boundary")
    func uncaughtErrors() throws {
        #expect(throws: JSError.syntax("unexpected character '@' at source offset 1")) {
            try JSContext().evaluate(" @")
        }
        #expect(throws: JSError.syntax("expected identifier")) {
            try JSContext().evaluate("eval('const =')", sourceName: "outer.js")
        }
        #expect(throws: JSError.type("boom")) { try JSContext().evaluate("throw new TypeError('boom')") }
        #expect(throws: JSError.host("uncaught JavaScript throw: 5")) { try JSContext().evaluate("throw 5") }
    }

    @Test(
        "Reject invalid scripts during parsing",
        arguments: [
            "'use strict'; 010", "'use strict'; with ({}) {}", "'use strict'; var eval;",
            "'use strict'; delete x;", "function f(a, a) { 'use strict'; }", "'use strict'; var public;",
            "break;", "var a = 1 var b = 2", "if (true) let x = 1;", "while (false) let [a] = [];",
            "if (true) label: function f() {}", "with ({}) function f() {}", "while (false) function f() {}",
            "'use strict'; label: function f() {}", "f() &&= 1;", "f() ??= 1;",
            "let twice; let twice;", "({ a = 1 })", "function f(a = 1) { 'use strict'; }",
            "function f() { super.x; }", "class A { constructor() {} constructor() {} }",
            "/(/", "/a**/", "/\\1/u", "/[b-a]/", "/(?<n>a)(?<n>b)/", "/a/gg", "/{1}/u",
            "class A { m() { return this.#missing; } }", "class A { #x; #x; }",
            "class A { #x; m() { delete this.#x; } }", "class A { x = arguments; }",
            "class A { static { return; } }", "class A { constructor; }", "var object = {}; object.#x;",
            "async function invalid(await) {}", "async await => await await", "async (await) => await 1",
            "if (true) async function value() {}", "if (false) ; else async function value() {}",
            "label: async function value() {}",
            "{ async function value() {} async function value() {} }",
            "{ async function value() {} function value() {} }",
            "{ function value() {} async function value() {} }",
            "switch (0) { case 0: async function value() {} default: function value() {} }",
            "({ async value: 1 })", "({ async method(await) {} })", "class A { async method(await) {} }",
            "({ async method(value = await) {} })", "class A { async method(value = await) {} }",
            "({ async method() { await:; } })", "class A { async method() { await:; } }",
            "class A { async constructor() {} }",
        ]
    )
    func earlyErrors(_ source: String) throws {
        do {
            try JSContext().checkSyntax(source)
            Issue.record("Accepted invalid source: \(source)")
        } catch JSError.syntax {}
    }

    @Test("standalone modules are strict, isolate bindings, and expose host metadata")
    func standaloneModules() throws {
        let context = JSContext()
        let metadata = JSObject()
        metadata["url"] = .string("memory:entry")
        context.setGlobal("shared", value: .number(2))

        #expect(
            try context.evaluateModule(
                "var shared = 3; const nested = () => import.meta.url; this === undefined && nested()",
                sourceName: "entry.js",
                importMeta: metadata
            ).description == "memory:entry"
        )
        #expect(try context.evaluate("shared").description == "2")
        #expect(try context.evaluate("typeof nested").description == "undefined")
        for source in ["010", "await value", "function read() { var await = 0 }"] {
            #expect(throws: (any Error).self) {
                try context.evaluateModule(source, sourceName: "module.js", importMeta: JSObject())
            }
        }
    }

    @Test("module-only and unresolved module syntax is rejected explicitly")
    func moduleSyntaxBoundaries() throws {
        #expect(throws: (any Error).self) {
            try JSContext().evaluateModule(
                "import value from 'dependency'",
                sourceName: "entry.js",
                importMeta: JSObject()
            )
        }
        #expect(throws: (any Error).self) {
            try JSContext().evaluateModule(
                "export const value = 1",
                sourceName: "entry.js",
                importMeta: JSObject()
            )
        }
        #expect(throws: (any Error).self) {
            try JSContext().evaluate("import.meta")
        }
    }

    @Test("module records expose raw static requests without resolving them")
    func parsedModuleRecords() throws {
        let context = JSContext()
        let record = try context.parseModule(
            "import value, * as space from 'first'; export { value as result }; export * from 'second';",
            sourceName: "entry.js",
            importMeta: JSObject()
        )
        #expect(record.requestedSpecifiers == ["first", "second"])
    }

    @Test("Dynamic imports return promises and report their active referrer")
    func dynamicImports() throws {
        let noHost = JSContext()
        #expect(
            try noHost.evaluate(
                "function later() { return import('deferred'); } 1",
                sourceName: "deferred.js"
            ).description == "1"
        )
        try noHost.evaluate(
            "var missing; import('absent').catch(error => missing = error instanceof TypeError)"
        )
        _ = try noHost.performMicrotaskCheckpoint()
        #expect(try noHost.evaluate("missing").description == "true")

        let context = JSContext()
        var requests: [JSDynamicImportRequest] = []
        context.setDynamicImportHandler { request in
            requests.append(request)
            return .string(request.specifier)
        }
        try context.evaluate(
            "var converted; import({ toString() { throw 7; } }).catch(reason => converted = reason)",
            sourceName: "script.js"
        )
        _ = try context.performMicrotaskCheckpoint()
        #expect(try context.evaluate("converted").description == "7")

        try context.evaluate(
            "var unsupported; import('with-options', {}).catch(error => unsupported = error instanceof TypeError)",
            sourceName: "script.js"
        )
        _ = try context.performMicrotaskCheckpoint()
        #expect(try context.evaluate("unsupported").description == "true")

        try context.evaluate(
            "var resolved; import('script-value').then(value => resolved = value)",
            sourceName: "script.js"
        )
        _ = try context.performMicrotaskCheckpoint()
        #expect(try context.evaluate("resolved").description == "script-value")

        try context.evaluate(
            "function retained() { return import('retained-value'); }",
            sourceName: "first.js"
        )
        _ = try context.evaluate("0", sourceName: "later.js")
        _ = try context.evaluate("retained()")

        try context.evaluate(
            "var asynchronous; async function load() { asynchronous = await import(await Promise.resolve('async-value')); } load()",
            sourceName: "async.js"
        )
        _ = try context.performMicrotaskCheckpoint()
        #expect(try context.evaluate("asynchronous").description == "async-value")

        _ = try context.evaluateModule(
            "import('module-value')",
            sourceName: "module.js",
            importMeta: JSObject()
        )
        #expect(
            requests.map(\.referrer) == [
                .script("script.js"),
                .script("first.js"),
                .script("async.js"),
                .module("module.js"),
            ]
        )
    }

    @Test("Sloppy block functions retain the Annex B declaration extension")
    func sloppyBlockFunctionsRemainValid() throws {
        try JSContext().checkSyntax("{ function value() {} function value() {} }")
        try JSContext().checkSyntax("if (true) function value() {}")
    }

    @Test("regular expression compilation and searching observe execution limits")
    func regularExpressionLimits() throws {
        #expect(throws: JSError.budgetExceeded("maximumSteps reached")) {
            try JSContext(limits: .init(maximumSteps: 64)).evaluate(
                "/z/.test('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa')"
            )
        }
        let limited = JSContext(limits: .init(maximumSourceLength: 32))
        limited.setGlobal("pattern", value: .string(String(repeating: "a", count: 64)))
        #expect(
            throws: JSError.budgetExceeded("regular expression source is larger than maximumSourceLength")
        ) {
            try limited.evaluate("new RegExp(pattern)")
        }
        let captureLimited = JSContext(limits: .init(maximumTokens: 16))
        captureLimited.setGlobal("pattern", value: .string(String(repeating: "()", count: 17)))
        #expect(throws: JSError.budgetExceeded("regular expression has too many capture groups")) {
            try captureLimited.evaluate("new RegExp(pattern)")
        }
    }

    @Test("native recursion, string growth and call depth stay bounded")
    func limits() throws {
        #expect(throws: JSError.self) {
            try JSContext().evaluate("var a = []; for (var i = 0; i < 100; i++) a = [a]; a.join()")
        }
        #expect(throws: JSError.self) {
            try JSContext().evaluate("var s = 'xxxxxxxxxxxxxxxx'; while (true) s += s;")
        }
        #expect(throws: JSError.budgetExceeded("maximumSteps reached")) {
            try JSContext().evaluate("try { while (true) {} } catch (e) {} finally { 1; }")
        }
        #expect(throws: JSError.budgetExceeded("maximumSteps reached")) {
            try JSContext().evaluate("new Array(4294967295).join()")
        }
        #expect(
            try JSContext().evaluate(
                "function f(n) { return n ? f(n - 1) : 0; } try { f(1000); } catch (e) { e instanceof RangeError; }"
            ).description == "true"
        )
    }

    @Test("host objects take part in prototype lookups")
    func hostObjects() throws {
        let context = JSContext()
        let host = JSObject()
        host["answer"] = .number(42)
        host.defineHostFunction("twice") { arguments in .number((Double(arguments[0].description) ?? 0) * 2) }
        context.setGlobal("host", value: .object(host))
        #expect(
            try context.evaluate("host.hasOwnProperty('answer') && typeof host.twice === 'function'")
                .description == "true"
        )
        #expect(try context.evaluate("host.twice.call(null, host.answer)").description == "84")
        #expect(try context.evaluate("host.added = [1, 2]; host.added").description == "[1,2]")
        #expect(host["added"] != nil)
    }
}
