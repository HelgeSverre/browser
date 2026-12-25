import Testing

@testable import JavaScript

@Suite("Bytecode execution")
struct BytecodeExecutionTests {
    private func function(_ source: String, in context: JSContext) throws -> JSObject {
        guard case .object(let function) = try context.evaluate("(\(source))") else {
            throw JSError.type("not a function")
        }
        return function
    }

    private func code(of function: JSObject) -> JSCode? {
        function.scriptFunction?.node.takeUnretainedValue().compiled
    }

    @Test(
        "Functions with expressions, branches and loops run as bytecode",
        arguments: [
            // The left operand keeps the value it had before the right one ran.
            ("let x = a; x = x + (x = b); return x * 10 + x;", "55"),
            ("return a++ + a + (b -= a) + b--;", "5"),
            ("a = a++; b = -b % 5; return a + b;", "-1"),
            (
                "let r = ''; for (let i = 0; i < 4; i++) { if (i == 1) continue; r += i > 2 ? 'x' : i; } return r;",
                "02x"
            ),
            (
                "let n = 0; o: for (;;) { do { if (++n > 5) break o; if (n % 2) continue o; } while (n < 9); } return n;",
                "6"
            ),
            (
                "return (a && b) + ':' + (0 || b) + ':' + (null ?? a) + ':' + !(a > b || b != 3);",
                "3:3:2:true"
            ),
            ("return (0 || a && null || b) + (null ?? (0 || b)) + (a || (a = 9)) + (a = 0 || a || b);", "10"),
            ("let c = 1; c = c && (c = 0, b) && a; return c + ':' + (c && 0 || b);", "2:3"),
            (
                "let r = ''; if (!(a > 9 || !(b && a) || b < 1) && !!b) r += 1; if (a && !b || !a || a > 1 && b) r += 2; if (!!!a) r += 3; return r;",
                "12"
            ),
            (
                "return (a < 0 ? 1 : a < 1 ? 2 : a < 3 ? 'x' : 4) + !!!b + - -a + ~~2.5 + typeof typeof a;",
                "xfalse22string"
            ),
            ("let c, d; c = d = a = b = 7; return c + d + a + b;", "28"),
            ("let c; const d = 1; c = d = a = 5;", "TypeError"),
            ("a &&= b; b ||= 9; let c = null; c ??= a = 7; return a + ',' + b + ',' + c;", "7,3,7"),
            (
                "return (a << 33) + (-1 >>> 28) + (-9 >> 1) + (2 ** 5 ^ 3) + (~a | 4) + (4294967297.5 & 3);",
                "47"
            ),
            (
                "return typeof a + typeof (a < b) + typeof void 0 + typeof -'2' + delete 1;",
                "numberbooleanundefinednumbertrue"
            ),
            (
                "let n = 0 / 0, r = ''; if (n < 1) r += 1; if (!(n < 1)) r += 2; if (n >= n) r += 3; if (n !== n) r += 4; if (1 > n) r += 5; return r;",
                "24"
            ),
            ("return 1 / ((a - a) * -1 % 5);", "-Infinity"),
            ("const c = 10n; let d = c; d++; return c * 2n + d-- - d + -c;", "11"),
            ("{ let a = 5; b += a; } return b * a;", "16"),
            ("var a, c; let d; return a + '' + c + d;", "2undefinedundefined"),
            ("return typeof this + (this === b);", "objectfalse"),
            ("c = a; let c;", "ReferenceError"),
            ("const c = a; c += b;", "TypeError"),
            ("throw a + b;", "5"),
            ("1 in a;", "TypeError"),
            // Members. The object and key keep the values they had before the rest ran.
            (
                "let o = {n: a, m: {n: b}}; o.m.n += o.n; o['m'].k = 1; return o.m.n + ':' + o.m.k + o.q;",
                "5:1undefined"
            ),
            ("let o = {n: 1}, p = o; o.n = (o = {n: 7}, o.n + a); return p.n + ':' + o.n;", "9:7"),
            ("let o = [1, 2, 3], i = 0; o[i] = o[i = 2] + i; o[i++] *= 2; return o + ':' + i;", "5,2,6:3"),
            ("let o = {n: 1}; return o.n++ + ++o.n + o.n-- + --o['n'] + ':' + o.n;", "8:1"),
            ("let o = {n: 5}; o = o.n++; return o;", "5"),
            (
                "let o = {a: 0, b: null, c: 1}; o.a ||= a; o.b ??= b; o.c &&= 9; o.c ||= 1; return o.a + o.b + o.c;",
                "14"
            ),
            (
                "let n = 0, o = {5: 1, k: 1}, k = {toString() { return 'k' + (this.n = 1) * 0 + 0 && (this.c = (this.c || 0) + 1, 'k'); }}; o[k] += a; o[k]++; return o.k + ':' + k.c;",
                "4:2"
            ),
            ("let o = {'1': a, '-0': b}; o['2'] = 5; return o['1'] + o['-0'] + o[2] + [7, 8]['1'];", "18"),
            (
                "return 'abc'.length + 'abc'[1] + [a, b].length + ({length: 4}).length + (5).length;",
                "3b24undefined"
            ),
            (
                "let o = [a]; o[1] = b; o.length = 1; o[2] = 1; return o.length + ':' + (1 in o) + o[1] + o[-1];",
                "3:falseundefinedundefined"
            ),
            ("let o = {n: 1}; return delete o.n && delete o['q'] && !('n' in o);", "true"),
            ("null.x;", "TypeError"),
            ("let o; o.x = a = 7;", "TypeError"),
            ("let o = null; o[a] = b;", "TypeError"),
            ("'use strict'; ('s').x = 1;", "TypeError"),
            // Optional chains.
            (
                "let o = {p: null, q: {r: a}}; return o.p?.x.y.z + ':' + o?.q?.r + (o.p?.[o = null] === void 0) + o.q['r'];",
                "undefined:2true2"
            ),
            // Literals.
            (
                "let x = b; x = [x, a, , ...[x, 1], , x]; return x.length + ':' + x + (2 in x) + (5 in x);",
                "7:3,2,,3,1,,3falsefalse"
            ),
            ("return [].length + [,].length + ([...'ab', a] + '') + [, a].length;", "1a,b,22"),
            (
                "let x = a; x = {x, y: x + 1, ['z' + x]: x, ...{x: 9, w: 1}}; return x.x + ':' + x.y + x.z2 + x.w;",
                "9:321"
            ),
            (
                "let o = {n: a, get g() { return this.n; }, set g(v) { this.n = v; }, __proto__: {p: b}}; o.g = 6; return o.g + o.p;",
                "9"
            ),
            (
                "let o = {__proto__: {m() { return 4; }}, m() { return super.m; }}; return o.m === o.__proto__.m;",
                "false"
            ),
            (
                "let x = a; x = `<${x}|${x + 1}>${``}`; return x + typeof /a/g + /b/g.flags + (() => 1).length;",
                "<2|3>objectg0"
            ),
            ("return `${{toString() { throw 2; }}}`;", "2"),
            // Names that closures share with the function. A conversion calls the closure.
            ("let x = a, f = {valueOf: () => x}; x += b; x++; return f + ':' + x-- + f;", "6:65"),
            ("const f = {valueOf: () => a++ + b}; b = 1; return f + f + a;", "11"),
            ("let x, y, f = {valueOf: () => x}; x = y = a = b; return f + y + a;", "9"),
            ("let x = null, f = {valueOf: () => x}; x &&= a; x ??= b; x ||= a; return f * 1;", "3"),
            ("let r = x => x; const f = {valueOf: () => c}; const c = a; c = 1;", "TypeError"),
            ("const f = {valueOf: () => c}; +f; const c = a;", "ReferenceError"),
            ("{ typeof c; let c = () => c; }", "ReferenceError"),
            (
                "let aNameThatIsLongerThanUsual = a; return +{valueOf: () => ++aNameThatIsLongerThanUsual};",
                "3"
            ),
            // Each iteration has its own names, and so has the initializer.
            (
                "const o = {}; for (let i = 0; i < 3; i++) o[i] = {toString: () => i++ + ''}; return o[0] + o[1] + o[2] + o[0];",
                "0121"
            ),
            (
                "let o; for (let i = 0, f = {valueOf: () => i}; i < 3; i++) o = f; return o + 1;",
                "1"
            ),
            (
                "let r = ''; o: for (let i = 0; i < 4; i++) { for (const k = {}; ; ) { let j = i, f = {toString: () => i + '' + j}; if (i == 1) continue o; if (i == 3) break o; r += f; break; } } return r;",
                "0022"
            ),
            (
                "let o = {}, i = 0; while (i < 3) { const k = i++; if (k == 1) continue; o[k] = {valueOf: () => k}; } return o[0] + ':' + o[2];",
                "0:2"
            ),
            (
                "let x = a; l: { let x = b, f = {valueOf: () => x}; if (x) break l; x = f; } return +{valueOf: () => x};",
                "2"
            ),
            // Function declarations, also in blocks.
            ("return typeof f + f.length; function f(x) { return g; } var g;", "function1"),
            (
                "let r = typeof f; { r += typeof f; function f() {} } return r + typeof f;",
                "undefinedfunctionfunction"
            ),
            (
                "const o = {toString: () => typeof f}; let r = o + ''; { function f() {} } return r + o;",
                "undefinedfunction"
            ),
            // Global names, and those of enclosing functions.
            ("globalThis.u = a; u += b; u++; return u + typeof u + typeof missing;", "6numberundefined"),
            ("return missing;", "ReferenceError"),
            ("missing++;", "ReferenceError"),
            ("implied = a; return delete implied && typeof implied;", "undefined"),
            // An assignment finds its target before the value is computed.
            (
                "'use strict'; globalThis.u = 1; u = +{valueOf() { delete globalThis.u; return 2; }};",
                "ReferenceError"
            ),
            ("'use strict'; missing = +{valueOf() { return globalThis.missing = 1; }};", "ReferenceError"),
            // The function object, its receiver and syntax that uses them from inside.
            ("this.u = b; return {valueOf: () => this.u} * a + typeof new.target;", "6undefined"),
            ("class C { static s = a; t = b; } let x = class extends C {}; return x.s + x.name;", "2x"),
        ]
    )
    func results(body: String, expected: String) throws {
        let context = JSContext()
        let function = try function("function (a, b) { \(body) }", in: context)
        let report = try self.function(
            "f => { try { return String(f(2, 3)); } catch (e) { return e instanceof Error ? e.name : String(e); } }",
            in: context
        )
        #expect(
            try context.interpreter.invoke(report, this: .undefined, [.object(function)]).description
                == expected
        )
        if JSBytecodeCompiler.isEnabled {
            #expect(code(of: function) is JSBytecode)
        }
    }

    @Test("Functions with other syntax still run", arguments: ["(() => a)()", "Number(a)"])
    func fallback(expression: String) throws {
        let context = JSContext()
        let function = try function("function (a) { let b = 1; return b && \(expression); }", in: context)
        #expect(try context.interpreter.invoke(function, this: .undefined, [.number(4)]).description == "4")
        #expect(code(of: function) is JSCompiledFunction)
    }

    @Test("Traces name the statement in functions of both kinds")
    func traces() throws {
        let context = JSContext()
        context.enableSourceTracking()
        let trace = try context.evaluate(
            """
            const thrower = { valueOf() { return new Error('e').stack; } };
            function plain(value) {
              let sum = 0;
              for (let i = 0; i < 2; i++) {
                if (i)
                  sum = value + sum;
              }
              return sum;
            }
            function caller() {
              return plain(thrower);
            }
            caller()
            """,
            sourceName: "trace.js"
        ).description
        let lines = trace.split(separator: "\n").dropFirst().map(String.init)
        try #require(lines.count >= 3)
        #expect(lines[0].contains("valueOf") && lines[0].contains("trace.js:1:"))
        #expect(lines[1].contains("plain") && lines[1].contains("trace.js:6:"))
        #expect(lines[2].contains("caller") && lines[2].contains("trace.js:11:"))
    }

    @Test("A loop without an end stops at the step limit")
    func limit() throws {
        let context = JSContext(limits: .init(maximumSteps: 500))
        #expect(throws: JSError.budgetExceeded("maximumSteps reached")) {
            try context.evaluate("(function () { for (;;) ; })()")
        }
    }

    @Test("The error of the step limit does not have the frames of an error that a script caught")
    func limitAfterCaughtError() throws {
        let context = JSContext(limits: .init(maximumSteps: 1000))
        context.enableSourceTracking()
        #expect(throws: JSError.budgetExceeded("maximumSteps reached")) {
            try context.evaluate(
                """
                function quiet() { try { throw new Error('old'); } catch {} }
                const value = { valueOf() { quiet(); return 0; } };
                function spin(value) { let sum = +value; for (;;) sum = sum + 1; }
                spin(value);
                """
            )
        }
        #expect(context.takeExceptionDetails()?.frames.compactMap(\.functionName) == ["spin"])
    }

    @Test("Registers release what a call stored in them")
    func references() throws {
        let context = JSContext()
        let function = try function(
            "function (a, b) { let c = a; a = 1; b = c; c = b; return c === b; }",
            in: context
        )
        weak var weakObject: JSObject?
        do {
            let object = JSObject()
            weakObject = object
            #expect(
                try context.interpreter.invoke(function, this: .undefined, [.object(object)]).description
                    == "true"
            )
        }
        #expect(weakObject == nil)
    }

    @Test(
        "Environment records release their values however the function leaves them",
        arguments: ["", "continue;", "break;", "break o;", "return;", "throw 1;"]
    )
    func records(exit: String) throws {
        let context = JSContext()
        let function = try function(
            """
            function (a) {
              o: for (let i = 0, first = a; i < 2; i++) {
                const held = a;
                if (i > 5) () => [held, first, i];
                \(exit)
              }
            }
            """,
            in: context
        )
        weak var weakObject: JSObject?
        do {
            let object = JSObject()
            weakObject = object
            _ = try? context.interpreter.invoke(function, this: .undefined, [.object(object)])
        }
        #expect(weakObject == nil)
        #expect(context.interpreter.executionState.pointee.frame == nil)
    }

    @Test("Numbers and Booleans have the parts in memory that the interpreter loop reads and writes")
    func layout() throws {
        #expect(MemoryLayout<JSValueWords>.size == MemoryLayout<JSValue>.size)
        func words(_ value: JSValue) -> JSValueWords {
            withUnsafeBytes(of: value) { $0.loadUnaligned(as: JSValueWords.self) }
        }
        for number in [0, -0.0, 1.5, -.infinity, .nan] {
            #expect(words(.number(number)).payload.bitPattern == number.bitPattern)
            #expect(words(.number(number)).tag == JSValueWords.numberTag)
        }
        #expect(words(.boolean(true)).payload.bitPattern & 0xFF == 1)
        #expect(words(.boolean(false)).payload.bitPattern & 0xFF == 0)
        #expect(words(.boolean(true)).tag == JSValueWords.booleanTag)
        for value: JSValue in [.undefined, .null, .string("a"), .object(JSObject())] {
            #expect(words(value).tag >= JSValueWords.otherTags)
        }
        for value: JSValue in [.undefined, .null, .number(2), .boolean(true)] {
            #expect(words(value).isPlain)
        }
        for value: JSValue in [
            .string("a"), .string("a longer text that has its own storage"), .object(JSObject()),
            .symbol(JSSymbol(nil)), .bigInt(try JSBigInt(1)),
        ] {
            #expect(!words(value).isPlain)
        }
    }
}
