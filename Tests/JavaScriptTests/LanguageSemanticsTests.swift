import Testing

@testable import JavaScript

@Suite("ECMAScript source validation and embedding semantics")
struct LanguageSemanticsTests {
    private func value(_ source: String) throws -> String {
        try JSContext().evaluate(source).description
    }

    @Test("uncaught JavaScript errors are translated at the embedding boundary")
    func uncaughtErrors() throws {
        #expect(throws: JSError.type("boom")) { try JSContext().evaluate("throw new TypeError('boom')") }
        #expect(throws: JSError.host("uncaught JavaScript throw: 5")) { try JSContext().evaluate("throw 5") }
    }

    @Test("strict mode rejects restricted syntax before execution")
    func strictModeEarlyErrors() throws {
        for source in [
            "'use strict'; 010", "'use strict'; with ({}) {}", "'use strict'; var eval;",
            "'use strict'; delete x;", "function f(a, a) { 'use strict'; }", "'use strict'; var public;",
        ] {
            #expect(throws: JSError.self, "\(source)") { try JSContext().evaluate(source) }
        }
    }

    @Test("statement positions reject declarations and invalid assignment targets")
    func statementPositionErrors() throws {
        for source in [
            "break;", "var a = 1 var b = 2", "if (true) let x = 1;", "while (false) let [a] = [];",
            "if (true) label: function f() {}", "with ({}) function f() {}", "while (false) function f() {}",
            "'use strict'; label: function f() {}", "f() &&= 1;", "f() ??= 1;",
        ] {
            #expect(throws: JSError.self, "\(source)") { try JSContext().evaluate(source) }
        }
    }

    @Test("declarations and patterns reject invalid source forms")
    func declarationAndPatternErrors() throws {
        for source in [
            "let twice; let twice;", "({ a = 1 })", "function f(a = 1) { 'use strict'; }",
            "function f() { super.x; }", "class A { constructor() {} constructor() {} }",
        ] {
            #expect(throws: JSError.self, "\(source)") { try JSContext().evaluate(source) }
        }
    }

    @Test("regular expression compilation rejects malformed patterns")
    func regularExpressionErrors() throws {
        for source in [
            "/(/", "/a**/", "/\\1/u", "/[b-a]/", "/(?<n>a)(?<n>b)/", "/a/gg", "/{1}/u", "new RegExp('[')",
        ] {
            #expect(throws: JSError.self, "\(source)") { try JSContext().evaluate(source) }
        }
    }

    @Test("regular expression compilation and searching observe execution limits")
    func regularExpressionLimits() throws {
        #expect(throws: JSError.budgetExceeded("maximumSteps reached")) {
            try JSContext(limits: .init(maximumSteps: 64)).evaluate(
                "/z/.test('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa')")
        }
        let limited = JSContext(limits: .init(maximumSourceLength: 32))
        limited.setGlobal("pattern", value: .string(String(repeating: "a", count: 64)))
        #expect(throws: JSError.budgetExceeded("regular expression source is larger than maximumSourceLength")) {
            try limited.evaluate("new RegExp(pattern)")
        }
        let captureLimited = JSContext(limits: .init(maximumTokens: 16))
        captureLimited.setGlobal("pattern", value: .string(String(repeating: "()", count: 17)))
        #expect(throws: JSError.budgetExceeded("regular expression has too many capture groups")) {
            try captureLimited.evaluate("new RegExp(pattern)")
        }
    }

    @Test("class element syntax validates private names and restricted forms")
    func classElementErrors() throws {
        for source in [
            "class A { m() { return this.#missing; } }", "class A { #x; #x; }",
            "class A { #x; m() { delete this.#x; } }", "class A { x = arguments; }",
            "class A { static { return; } }", "class A { constructor; }", "var object = {}; object.#x;",
        ] {
            #expect(throws: JSError.self, "\(source)") { try JSContext().evaluate(source) }
        }
        #expect(try value("#!ignored first line\n1 + 1") == "2")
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
            try value(
                "function f(n) { return n ? f(n - 1) : 0; } try { f(1000); } catch (e) { e instanceof RangeError; }")
                == "true")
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
                .description == "true")
        #expect(try context.evaluate("host.twice.call(null, host.answer)").description == "84")
        #expect(try context.evaluate("host.added = [1, 2]; host.added").description == "[1,2]")
        #expect(host["added"] != nil)
    }
}
