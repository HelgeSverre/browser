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
            // Calls. The arguments that a function does not take, or does not get.
            (
                "const f = (x, y) => x + ':' + y; return f(a) + f(a, b) + f(a, b, 4, 5, 6, 7, 8, 9);",
                "2:undefined2:32:3"
            ),
            ("const f = (x, y) => x + y; return f(a, a = 5) + f(f(a, b), f(1, f(1, 1)));", "18"),
            (
                "function f(n) { let x, y = n, z; return n ? f(n - 1) + (x === z && y) : 0; } return f(9);",
                "45"
            ),
            (
                "let o = {n: a, f(x) { return this.n + x; }}; return o.f(b) + o['f'](1) + (0, o.f)?.call(o, 4);",
                "14"
            ),
            (
                "function f() { return typeof this; } return f() + f.call(1) + f.call() + (() => this === 1)();",
                "objectobjectobjectfalse"
            ),
            (
                "const o = {f() { return this === o; }, n: null}; return [o?.f(), o.n?.f(x), o.g?.(x), o.f?.(), (o?.f)(), o?.n?.f.g(x)] + '';",
                "true,,,true,true,"
            ),
            ("let o = null; (o?.f)();", "TypeError"),
            ("a();", "TypeError"),
            ("({}).f(a);", "TypeError"),
            ("const f = (...r) => r.length; return f(...[a, b], 1, ...'xy') + Math.max(...[a, 9], b);", "14"),
            (
                "class C { #p(x) { return x + a; } f(o) { return this.#p(1) + (o?.#p(1) ?? 5); } } return new C().f(null);",
                "8"
            ),
            (
                "return 'xay'.match(/a/).index + ':' + 'aXa'.match(/a/g).length + ({match: r => r.source}).match(/q/);",
                "1:2q"
            ),
            // Functions that only call another one.
            (
                "function f(x, y) { return [this?.n, x, y, arguments.length] + ''; } return [f.call({n: 1}, a), f.call(), f.apply({n: 2}, [a, b, 4]), f.apply(), f.apply({n: 3}, {length: 2, 1: b}), Reflect.apply(f, {n: 4}, [b])].join('|');",
                "1,2,,1|,,,0|2,2,3,3|,,,0|3,,3,2|4,3,,1"
            ),
            (
                "function f() { return [this.n, ...arguments] + ''; } const g = f.bind({n: 1}, a), h = g.bind(null, b); return g() + '|' + h(4) + '|' + h.call({n: 9}, 5) + '|' + Math.max.bind(null, 7).apply(null, [a, 8]);",
                "1,2|1,2,3,4|1,2,3,5|8"
            ),
            (
                "const f = x => x; return f.call.call.call(f, null, b) + ({apply: (x, y) => y.length}).apply(1, [a, b, 1]);",
                "6"
            ),
            ("Function.prototype.call.call(a);", "TypeError"),
            // Constructors.
            (
                "function P(x) { this.x = x; } P.prototype.f = function () { return this.x; }; const p = new P(a); return p.f() + ':' + (p instanceof P) + new P(...[b]).x;",
                "2:true3"
            ),
            (
                "function P(r) { this.x = 1; return r; } return typeof new P(a) + new P({x: 5}).x + new P(null).x + typeof new (function () { return {t: new.target}; })().t;",
                "object51function"
            ),
            (
                "class A { y = b; constructor(x) { this.x = x; this.t = new.target.name; } } class B extends A { constructor(x) { super(x + 1); } f() { return super.g?.() ?? this.x; } } const o = new B(a); return o.f() + o.y + o.t + new A(1).t;",
                "6BA"
            ),
            ("class A {} A();", "TypeError"),
            ("new (() => 1)();", "TypeError"),
            ("new a();", "TypeError"),
            // Arguments objects.
            (
                "return (function (x, y) { arguments[0] = 9; y = 7; arguments[2] = 1; return [x, arguments[1], arguments.length, arguments.callee.length, ...arguments] + ''; })(a, b, 4);",
                "9,7,3,2,9,7,1"
            ),
            (
                "return (function (x, y) { 'use strict'; arguments[0] = 9; y = 7; return [x, ...arguments] + ''; })(a, b, 4);",
                "2,9,3,4"
            ),
            (
                "return (function (x, y) { y = 7; const f = () => arguments[1] + arguments.length; return f(); })(a) + '' + (function (x) { var arguments; return arguments[0]; })(b);",
                "NaN3"
            ),
            (
                "const f = function (x) { let arguments = 5; return arguments + x; }, g = arguments => arguments, h = function () { return typeof arguments; function arguments() {} }; return f(a) + g(b) + h();",
                "10function"
            ),
            (
                "function f(x, y) { return [this?.n, x, y, arguments.length] + ''; } const l = [a, b]; l.length = 3; return Reflect.apply(f, {n: 1}, [a, b, 4]) + '|' + Reflect.apply(f, null, l) + '|' + f.apply(null, l) + '|' + ({apply: (...x) => x.length}).apply(1, 2, [a]);",
                "1,2,3,3|,2,3,3|,2,3,3|3"
            ),
            (
                "const v = new Uint8Array(2); v[1] = 255 + a; v[2] = 1; v[-0] = b; return [v[1], v[2], v[0], v[0.5]] + '';",
                "1,,3,"
            ),
            // A loop calls the function and the receiver that the call before it has left in place, or others.
            (
                "function P() {} P.prototype.m = function () { return this.n; }; const o = new P(), p = new P(); o.n = 1; p.n = 5; let s = 0; for (let i = 0; i < 8; i++) { if (i == 2) P.prototype.m = function () { return this.n * 10; }; if (i == 4) o.m = () => 100; if (i == 6) delete P.prototype.m; s += (i & 1 ? p : o).m?.() ?? 1000; } return s;",
                "1316"
            ),
            (
                "const f = x => x + 1, g = x => x * 2; let h = f, s = 0; for (let i = 0; i < 4; i++) { s += h(g(i), h = i & 1 ? f : g); s += [f, g][i & 1](s); } return s;",
                "195"
            ),
            (
                "class A { get x() { return a; } static y = b; } const o = new A(), e = Object.create(Object.create(null)); let s = ''; for (let i = 0; i < 3; i++) s += o.x + '' + o.none + A.y + e.x; return s;",
                "2undefined3undefined2undefined3undefined2undefined3undefined"
            ),
            // The register for the value of a call holds an object or a string before the call.
            (
                "let o = {n: 0}; for (let i = 0; i < 5; i++) o = (x => ({n: x.n + i}))(o); let s = ''; const f = (x, y) => x + y; for (let i = 0; i < 4; i++) s = f(s, i); return o.n + s;",
                "100123"
            ),
            // A call without a receiver follows a call of a method in the same registers.
            (
                "'use strict'; const o = {m(x) { return this === o ? x : -100; }}, f = function (x) { return this === undefined ? x : -100; }; let s = 0; for (let i = 0; i < 4; i++) { s += o.m(i); s += f(i); s += o.m(f(i)); } return s;",
                "18"
            ),
            // A register that holds a string or an object takes a number or a Boolean next.
            (
                "let s = 0, k; const keys = ['x', 'yy', 'zzz']; for (let i = 0; i < 6; i++) { k = keys[i % 3]; s += k.length; k = i & 3; s += k; k = {v: i}; k = -i; k = 't' + i; k = !i; s += k ? 10 : 1; k = [i]; k = i < 3; } return s + String(k);",
                "34false"
            ),
            // The length of an array and a property of an object replace the array and the object.
            (
                "const lists = [[1, 2, 3], [], [4]]; let s = ''; for (let i = 0; i < 6; i++) { let x = lists[i % 3]; x = x.length; s += x; let y = {next: {next: null, v: i}, v: 0}; y = y.next; y = y.v; s += y; } return s;",
                "300112330415"
            ),
            // A loop calls built-in methods of the same string, array and object again.
            (
                "const t = 'abcdef', list = [3, 1, 2]; let s = ''; for (let i = 0; i < 4; i++) { s += t.charCodeAt(i) + t.charAt(i) + list.indexOf(i) + Math.max(i, 2); } return s;",
                "97a-1298b1299c22100d03"
            ),
            // Runaway recursion ends in an error that a script can catch, and leaves nothing behind.
            (
                "let n = 0; function f() { n++; return f() + 1; } const g = {get x() { return this.x; }}, t = f => { try { f(); } catch (e) { return e.name; } }; return t(f) + (n > 10) + t(() => g.x) + t(function m() { return [1].map(m); }) + a;",
                "RangeErrortrueRangeErrorRangeError2"
            ),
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

    @Test(
        "Functions with other syntax still run",
        arguments: ["switch (a) { default: return a; }", "try { return a; } catch {}"]
    )
    func fallback(statement: String) throws {
        let context = JSContext()
        let function = try function("function (a) { \(statement) }", in: context)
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

    @Test("A trace has the calls of a function that runs again")
    func traceOfCalls() throws {
        let context = JSContext()
        context.enableSourceTracking()
        let trace = try context.evaluate(
            """
            function fail(n) {
              if (n) return fail.call(null,
                n - 1);
              new Thing(n);
            }
            function Thing(value) {
              throw new Error(value);
            }
            function outer() {
              return [0].map(
                () => fail(1));
            }
            let text; try { outer(); } catch (e) { text = e.stack; }
            text
            """,
            sourceName: "calls.js"
        ).description
        let positions = trace.split(separator: "\n").dropFirst().compactMap { line in
            line.split(separator: "calls.js:").last?.split(separator: ":").first
        }
        #expect(positions.prefix(4) == ["7", "4", "2", "11"])
        #expect(positions.contains("10") && positions.last == "13")
    }

    @Test("A function of code that is not strict is entered from strict code, and the other way around")
    func strictness() throws {
        let context = JSContext()
        let result = try context.evaluate(
            """
            var frozen = Object.freeze({});
            function loose() { frozen.x = 1; return 1; }
            function strict() { 'use strict'; let n = loose(); try { frozen.x = 1; } catch { n += 2; } return n; }
            function both() { const n = strict(); frozen.x = 1; try { bad(); } catch { frozen.x = 1; } return n; }
            function bad() { 'use strict'; frozen.x = 1; }
            both()
            """
        )
        #expect(result.description == "3")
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

    @Test(
        "Calls release their arguments however they end",
        arguments: [
            "f(a);", "f(1, 2, 3, a);", "f.call(a, a);", "f.apply(a, [a, a, a]);", "f.bind(a, a)(a);",
            "Object.is(a, a);", "new f(a);", "f(a, missing);", "a.missing(a);", "a(a);", "new a(a);", "g(a);",
            "new g(a);", "[a].map(g);", "h(a);", "f(...[a], a);",
            "for (let i = 0; i < 3; i++) { f(a); ({m: f}).m(a); f(f(a), f(a)); }",
            "a.f = f; for (let i = 0; i < 3; i++) a.f(a); (x => x)(a.f(a));",
            "a.f = f; for (let i = 0; i < 3; i++) a.f(i ? a.f(a) : g);",
            "let x = a; x = f(x); x = Object.is(x, x); x = [a].map(f); x = f(a);",
            "a.f = f; let x = a.f(a); x = f(a); x = a.f(x); f(x);",
            "for (let i = 0; i < 3; i++) { [a].indexOf(a); a.hasOwnProperty('x'); Object.keys(a); }",
            "let x; for (let i = 0; i < 3; i++) { x = a; x = i + 1; x = [a]; x = i < 2; x = {a}; x = -i; }",
            "let x; for (let i = 0; i < 3; i++) { x = [a, a]; x = x.length; x = {a}; x = x.a; x = {a}; }",
        ]
    )
    func arguments(call: String) throws {
        let context = JSContext()
        let function = try function(
            """
            function (a) {
              function f(x) { const y = x; return y; }
              function g(x) { const y = [x]; f(y, x); throw 1; }
              function h(x, y) { arguments[1] = x; y = arguments; return h.name; }
              \(call)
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
        _ = context.collectCycles()
        #expect(weakObject == nil)
        #expect(context.interpreter.executionState.pointee.frame == nil)
        #expect(context.interpreter.executionState.pointee.callDepth == 0)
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
        for (value, payload): (JSValue, UInt64) in [(.undefined, 0), (.null, 1)] {
            #expect(words(value).payload.bitPattern == payload)
            #expect(words(value).second == 0)
            #expect(words(value).tag == JSValueWords.undefinedTag)
        }
        let object = JSObject()
        #expect(words(.object(object)).tag == JSValueWords.objectTag)
        #expect(
            UInt(words(.object(object)).payload.bitPattern)
                == UInt(bitPattern: Unmanaged.passUnretained(object).toOpaque())
        )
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
