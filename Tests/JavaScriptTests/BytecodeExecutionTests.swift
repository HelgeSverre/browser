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

    private func code(of function: JSObject) -> JSBytecode? {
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
            // A switch jumps to the first clause that equals its value, and goes on into the clauses behind it.
            (
                "let r = ''; for (let i = -1; i < 7; i++) { switch (i) { case 0: r += 'a'; break; case 1: r += 'b'; case a: r += 'c'; break; case 5: continue; default: r += '-'; case 4: r += 'e'; } r += '.'; } return r;",
                "-e.a.bc.c.-e.e.-e."
            ),
            (
                "let r = ''; for (let i = -2; i < 9; i += 0.5) switch (i) { case 0: r += 'a'; break; case 1: r += 'b'; case 2: r += 'c'; break; case 7: r += 'h'; break; case -1: r += 'm'; } return r;",
                "mabcch"
            ),
            (
                "let r = ''; for (const v of [1, 1000, -7, 0.5, -0, NaN, '1', null, 1e21, 2 ** 32 + 1]) switch (v) { case 1: r += 'a'; break; case 1000: r += 'b'; break; case -7: r += 'c'; break; case 0.5: r += 'd'; break; case 0: r += 'z'; break; case 1e21: r += 'B'; break; default: r += '?'; } return r;",
                "abcdz???B?"
            ),
            (
                "let n = 0, x = b; switch (x) { case n++: return 'a' + n; case x = 3: return 'b' + n + x; case n++: return 'c'; } return n;",
                "b13"
            ),
            (
                "let x = 1, r = ''; switch (x) { case (x = a, 5): r += 'a'; break; case 1: r += 'b'; break; case 2: r += 'c'; } return r + x;",
                "b2"
            ),
            (
                "let r = ''; for (const v of ['a', 'ab', 1, 1n, null]) switch (v) { case 'a': r += 1; break; case 'a' + 'b': r += 2; break; case 1n: r += 3; default: r += 4; } return r;",
                "124344"
            ),
            (
                "let n = 0; switch (n++) {} switch (n++) { default: } switch (2) { case 2: n += 10; case 2: n += 100; } return n;",
                "112"
            ),
            (
                "let r = ''; for (let i = 0; i < 3; i++) switch (i) { case 0: let c = 'x'; r += c; break; case 1: try { r += c; } catch (e) { r += e.name; } break; default: function g() { return 'g'; } r += g() + typeof c; } return r;",
                "ReferenceError"
            ),
            (
                "const f = []; for (let i = 0; i < 2; i++) switch (i) { default: let k = i * a; f.push(() => k); } o: switch (1) { case 1: for (;;) break o; } return f[0]() + '' + f[1]();",
                "02"
            ),
            // An error goes to the innermost `catch` and runs the `finally` blocks on its way.
            ("try { throw new TypeError('x'); } catch (e) { return e.name + e.message; }", "TypeErrorx"),
            ("try { null.x; } catch { return a; } finally { b = 9; }", "2"),
            (
                "try { throw {x: a, y: [b, 4]}; } catch ({x, y: [c, d], z = 5}) { return x + c + d + z; }",
                "14"
            ),
            (
                "const f = []; for (let i = 0; i < 2; i++) try { throw i; } catch (e) { f.push(() => e + a); } return f[0]() + '' + f[1]();",
                "23"
            ),
            ("var e = 'outer'; try { throw 'inner'; } catch (e) { var e = 'assigned'; } return e;", "outer"),
            (
                "const r = []; try { try { throw 1; } catch (e) { throw e + a; } finally { r.push('f'); } } catch (e) { r.push(e); } return r + '';",
                "f,3"
            ),
            ("try { try { throw 1; } finally { throw a; } } catch (e) { return e; }", "2"),
            (
                "const r = []; function f(n) { if (!n) throw 'deep'; try { return f(n - 1); } finally { r.push(n); } } try { f(3); } catch (e) { r.push(e); } return r + '';",
                "1,2,3,deep"
            ),
            (
                "const r = [1, a].map(x => { try { if (x == 1) null.x; return 'ok'; } catch (e) { return e.name; } finally { b += x; } }); return r + ':' + b;",
                "TypeError,ok:6"
            ),
            ("const g = {get x() { throw 'g'; }}; try { return g.x; } catch (e) { return 'c' + e; }", "cg"),
            (
                "function f(x, y) { throw x + y; } try { f(a, b, a + b); } catch (e) { return e + a + b; }",
                "10"
            ),
            (
                "const r = []; for (let i = 0; i < 2; i++) { let k = i * a; try { let z = k + 1; r.push(() => z); if (i) throw z; } catch (e) { r.push(() => e + k); } finally { let w = k; r.push(() => w); } } return r.map(f => f()) + '';",
                "1,0,3,5,2"
            ),
            ("try { c; let c; } catch (e) { return e.name; }", "ReferenceError"),
            (
                "let r = ''; try { r += 'a'; } catch (e) { r += 'b'; } r += 'c'; try { throw 1; } catch (e) { r += 'd'; } finally { r += 'e'; } return r;",
                "acde"
            ),
            // A jump out of a `try` statement runs its `finally` block, which can replace the jump.
            ("let x = 1; function f() { try { return x; } finally { x = a; } } return f() + ',' + x;", "1,2"),
            (
                "function f() { try { throw 1; } catch (e) { return 'c'; } finally { return 'f'; } } return f();",
                "f"
            ),
            ("l: try { return 'try'; } finally { break l; } return 'after';", "after"),
            (
                "let r = ''; for (let i = 0; i < 4; i++) { try { if (i == 1) continue; if (i == 3) break; r += i; } finally { r += 'f'; } } return r;",
                "0ff2ff"
            ),
            (
                "let r = ''; o: for (let i = 0; i < 3; i++) { for (let j = 0; j < 3; j++) { try { try { if (j == 1) continue o; if (i == 2) break o; r += j; } finally { r += 'x'; } } finally { r += 'y'; } } } return r;",
                "0xyxy0xyxyxy"
            ),
            (
                "let r = ''; function f() { for (let i = 0; i < 3; i++) { try { try { if (i == 1) return 'v' + i; } finally { r += 'p' + i; } } finally { r += 'q' + i; } } } return f() + r;",
                "v1p0q0p1q1"
            ),
            ("let r = ''; l: { try { break l; } finally { r += 'f'; } r += 'no'; } return r;", "f"),
            (
                "function f() { try { return 1; } finally { try { throw 2; } catch (e) { b = e; } } } return f() + ':' + b;",
                "1:2"
            ),
            (
                "function f() { for (;;) { try { return 1; } finally { continue; } } } function g() { let n = 0; while (n++ < 3) { try { return n; } finally { if (n < 3) continue; } } } return g();",
                "3"
            ),
            // Loops over the values of an iterator, which a jump out of the loop closes.
            (
                "let s = 0; for (var x of [1, a, b]) s += x; for (const y of new Set([4, 4, 5])) s += y; for (const [k, v] of new Map([[1, 2]])) s += k * v; return s + ':' + x;",
                "17:3"
            ),
            (
                "Array.prototype[1] = 'p'; const r = []; try { for (const x of [1, , 3]) r.push(x); } finally { delete Array.prototype[1]; } return r + '';",
                "1,p,3"
            ),
            (
                "const l = [1, 2], r = []; for (const x of l) { r.push(x); if (l.length < 5) l.push(x * 10); else l.length = 4; } return r + '';",
                "1,2,10,20"
            ),
            (
                "const r = []; for (const c of 'a\\ud83d\\ude00b') r.push(c.length); for (const x of new Uint8Array([a, b])) r.push(x); return r + '';",
                "1,2,1,2,3"
            ),
            (
                "const f = []; for (const x of [1, 2, 3]) f.push(() => x); for (let x of [5]) f.push(() => x++, () => x); return f.map(g => g()) + '';",
                "1,2,3,5,6"
            ),
            (
                "try { for (let x of [x]) {} } catch (e) { b = e.name; } try { for (const x of [1]) x = 2; } catch (e) { b += e.name; } return b;",
                "ReferenceErrorTypeError"
            ),
            (
                "const o = {}, l = []; for (o.p of [1, a]) ; for (l[l.length] of [5, 6]) ; for (const {x, y = 7} of [{x: 1}, {x: 2, y: 3}]) l.push(x + y); return o.p + ':' + l;",
                "2:5,6,8,5"
            ),
            (
                "const r = []; for (const v of [5, null, {}]) try { for (const x of v) ; } catch (e) { r.push(e.name); } return r + '';",
                "TypeError,TypeError,TypeError"
            ),
            (
                "const l = [1, 2]; l[Symbol.iterator] = function* () { yield 9; }; const r = []; for (const x of l) r.push(x); const old = Array.prototype[Symbol.iterator]; Array.prototype[Symbol.iterator] = function* () { yield 'p'; }; try { for (const x of [1, 2]) r.push(x); } finally { Array.prototype[Symbol.iterator] = old; } return r + '';",
                "9,p"
            ),
            (
                "let l = [1, 2], r = []; for (const x of l) { l = [9]; r.push(x); } return r + '|' + l + (function () { let s = ''; for (const x of arguments) s += x; return s; })(a, b);",
                "1,2|923"
            ),
            (
                "const p = Object.getPrototypeOf([][Symbol.iterator]()), r = []; p.return = function () { r.push(typeof this.next); return {}; }; try { for (const x of [1, 2]) break; for (const x of [1]) ; } finally { delete p.return; } return r + '';",
                "function"
            ),
            (
                "try { for (const x of {[Symbol.iterator]() { return {next: 5}; }}) ; } catch (e) { b = e.name; } const l = [7]; l.next = () => ({done: true}); for (var x of {[Symbol.iterator]: () => l}) ; return b + x;",
                "TypeErrorundefined"
            ),
            (
                "const r = [], it = l => { let i = 0; return {[Symbol.iterator]() { return this; }, next: () => l[i++]}; }; for (const x of it([{done: false, value: 1}, {value: 2, done: false}, {value: 3}, {done: 0, value: 4, more: 1}, Object.create({done: false, value: 5}), {get done() { r.push('d'); return false; }, get value() { r.push('v'); return 6; }}, {done: 1, get value() { r.push('unread'); }}])) r.push(x); const [x, y, z] = it([{value: 7, done: false}, {done: false, value: 8}, {done: true, value: 9}]); return r + '|' + [x, y, z];",
                "1,2,3,4,5,d,v,6|7,8,"
            ),
            (
                "const r = [], l = [1, 2], first = Object.getPrototypeOf(l[Symbol.iterator]()); for (const p of [Object.getPrototypeOf(first), Object.prototype]) { p.return = function () { r.push('closed'); return {}; }; try { for (const x of l) { r.push(x); break; } } finally { delete p.return; } for (const x of l) { r.push(x); break; } } return r + '';",
                "1,closed,1,1,closed,1"
            ),
            (
                "const r = [], l = [1, , 3]; for (const [i, x] of l.entries()) { if (i == 0) l.push(4); r.push(i + ':' + x); } for (const x of Array.prototype.values.call({length: 2, 0: 'a', get 1() { return 'g'; }})) r.push(x); return r + '';",
                "0:1,1:undefined,2:3,3:4,a,g"
            ),
            // Loops over the names of the properties of an object.
            (
                "const r = []; for (var k in {y: 1, x: 2, 1: 3}) r.push(k); function P() { this.own = 1; } P.prototype.inh = 2; for (const k in new P()) r.push(k); return r + ':' + k;",
                "1,y,x,own,inh:x"
            ),
            (
                "const o = {x: 1, y: 2, z: 3}, r = []; for (const k in o) { r.push(k); delete o.y; } let n = 0; for (const k in null) n++; for (k in undefined) n++; return r + ':' + n;",
                "x,z:0"
            ),
            (
                "const r = []; for (const k in 'ab') r.push(k); for (const k in [5, , 6]) r.push(k); const f = []; for (let k in {x: 1, y: 2}) f.push(() => k); return r + ':' + f.map(g => g());",
                "0,1,0,2:x,y"
            ),
            (
                "let r = ''; for (const k in {w: 1, x: 2, y: 3, z: 4}) { if (k == 'x') continue; if (k == 'z') break; r += k; } const o = {}; for (o.k in {q: 1}) ; for (const [c, d] in {xy: 1}) r += d + c; return r + o.k;",
                "wyyxq"
            ),
            (
                "const o = Object.create({x: 1, y: 2}); Object.defineProperty(o, 'x', {value: 1, enumerable: false}); const r = []; for (const k in o) r.push(k); return r + '';",
                "y"
            ),
            (
                "const r = [], names = (o, f) => { const l = []; for (const k in o) { l.push(k); f(o, k); } r.push(l.join('')); }; names({x: 1, y: 2, z: 3}, o => delete o.z); names({x: 1, y: 2, z: 3}, (o, k) => delete o[k]); names({w: 1, x: 2, y: 3, z: 4}, (o, k) => { if (k == 'w') o.late = 1; if (k == 'x') delete o.y; }); names({x: 1, y: 2}, (o, k) => { o.y = k; }); return r + '';",
                "xy,xyz,wxz,xy"
            ),
            (
                "const p = {x: 'p', z: 1}, top = {x: 1, y: 2}, mid = Object.create(top); Object.defineProperty(mid, 'x', {value: 1, enumerable: false}); const r = []; let o = Object.create(p); o.x = 1; o.w = 2; for (const k in o) { r.push(k); if (k == 'x') delete o.x; } o = Object.create(mid); o.v = 1; for (const k in o) r.push(k); class C { constructor() { this.q = 1; } m() {} } C.prototype.e = 1; for (const k in new C()) r.push(k); return r + '';",
                "x,w,z,v,y,q,e"
            ),
            (
                "const r = [], o = {}; for (let i = 0; i < 20; i++) o['k' + i] = i; const q = Object.create(o); q.k3 = 1; q.own = 1; for (const k in q) r.push(k); Object.prototype.zz = 1; try { for (const k in [5]) r.push(k); for (const k in function () {}) r.push(k); } finally { delete Object.prototype.zz; } return r.length + ':' + r.slice(0, 3) + r.slice(-4);",
                "24:k3,own,k0k19,0,zz,zz"
            ),
            // Patterns take objects and iterators apart.
            (
                "const {x, y: {c = 5, ...d}, ['e' + 1]: e = 9, ...rest} = {x: 1, y: {p: 1, q: a}, e1: undefined, z: b}; return [x, c, Object.keys(d), e, Object.keys(rest)].join('|');",
                "1|5|p,q|9|z"
            ),
            (
                "const [x, , y = 5, [c, d] = [7, 8], ...e] = [1, a, undefined, undefined, 9, b]; return [x, y, c, d, e].join('|');",
                "1|5|7|8|9,3"
            ),
            (
                "[a, b] = [b, a]; let r; r = ({a, b} = {a: b, b: a, c: 0}); return a + ',' + b + Object.keys(r);",
                "2,3a,b,c"
            ),
            (
                "var o = {a: 1, b: 2}; ({a: o, b} = o); var p = {p: 4, q: 5}; var {p, q} = p; return o + ',' + b + p + q;",
                "1,245"
            ),
            (
                "const r = []; for (const f of [() => { const {x} = null; }, () => { const [x] = undefined; }, () => { let {x = y, y} = {}; }, () => { let [x = x] = []; }, () => { const [x] = [1]; [x] = [2]; }]) try { f(); } catch (e) { r.push(e.name); } return r + '';",
                "TypeError,TypeError,ReferenceError,ReferenceError,TypeError"
            ),
            (
                "const {length, toFixed} = 'abc', {valueOf} = 1, [x, y, ...z] = 'h\\ud83d\\ude00lo'; return length + typeof toFixed + typeof valueOf + x + y.length + z;",
                "3undefinedfunctionh2l,o"
            ),
            (
                "const r = [], o = {get x() { r.push('get x'); }, get y() { r.push('get y'); return 2; }}; const {x = (r.push('default'), 1), y = r.push('no')} = o; return r + ':' + (x + y);",
                "get x,default,get y:3"
            ),
            (
                "const o = {}, l = []; ({x: o.x, y: l[0], z: o['y']} = {x: 1, y: a, z: b}); [o.z, l[1]] = [4, 5]; return [o.x, o.y, o.z, l].join('|');",
                "1|3|4|2,5"
            ),
            (
                "const r = [], o = {set x(v) { r.push('set' + v); }}; ({x: (r.push('target'), o).x} = (r.push('source'), {get x() { r.push('get'); return 1; }})); return r + '';",
                "source,target,get,set1"
            ),
            (
                "const k = 'y', s = Symbol(), {x, [k]: q, [s]: t, ...u} = {x: 1, y: a, z: b, 5: 4, [s]: 7}; return Object.keys(u) + '|' + q + t + Object.getOwnPropertySymbols(u).length;",
                "5,z|270"
            ),
            (
                "const {f = function () {}, g = () => {}, h = class {}} = {}, [k = function () {}] = []; let x = 5, y; [x = x + 1, y = x] = []; return [f.name, g.name, h.name, k.name, x, y] + '';",
                "f,g,h,k,6,6"
            ),
            (
                "let {x, y} = {x: 1, y: a}; const f = () => x + y; x = 10; [globalThis.u8, u9] = [1, 2]; ({u7 = b} = {}); return f() + u8 + u9 + u7;",
                "18"
            ),
            (
                "const l = [1, 2, 3], [x, y = (l.length = 2, 9), z] = l; let c, d, e; [c] = [d, e] = [4, 5]; let s = ''; for (var [p, q] = [1, a]; p < 3; p++) s += p + q; return [x, y, z, c, d, e, s] + '';",
                "1,2,3,4,4,5,34"
            ),
            (
                "function f(...r) { return r.length; } return f(...[1, a], ...'xy', ...new Set([b])) + ':' + [...'ab', 0, ...[a]] + JSON.stringify({...{x: 1}, ...null, ...'hi'});",
                "5:a,b,0,2{\"0\":\"h\",\"1\":\"i\",\"x\":1}"
            ),
            // An iterator that a pattern has not used up is closed, also after an error.
            (
                "const r = []; function it(n) { let i = 0; return {[Symbol.iterator]() { return this; }, next() { r.push('n'); return i < n ? {value: i++, done: false} : {done: true}; }, return() { r.push('r'); return {}; }}; } const [x] = it(3); r.push('|'); const [y, z, w] = it(2); r.push('|'); const [p, ...q] = it(2); r.push('|'); const [] = it(3); r.push('|'); const [, , v] = it(5); return r.join('') + [x, y, z, w, p, q, v];",
                "nr|nnn|nnn|r|nnnr0,0,1,,0,1,2"
            ),
            (
                "const r = []; function it(n) { let i = 0; return {[Symbol.iterator]() { return this; }, next() { r.push('n'); return i < n ? {value: i++, done: false} : {done: true}; }, return() { r.push('r'); return {}; }}; } const o = {set x(v) { throw 't'; }}, fail = () => { throw 'd'; }; try { const [x = fail()] = it(0); } catch (e) { r.push(e); } try { const [x, y = fail()] = it(5); } catch (e) { r.push(e); } try { [o.x] = it(3); } catch (e) { r.push(e); } return r.join('');",
                "ndnnrnrt"
            ),
            (
                "const r = []; function it(fail, close) { let i = 0; return {[Symbol.iterator]() { return this; }, next() { if (i == fail) throw 'next'; return {value: i++, done: false}; }, return: close}; } for (const f of [() => { const [x, y] = it(1, () => r.push('no')); }, () => { for (const x of it(1, () => r.push('no'))) ; }, () => { for (const x of it(9, () => { throw 'close'; })) break; }, () => { for (const x of it(9, () => { throw 'close'; })) throw 'body'; }, () => { for (const x of it(9, () => 1)) break; }, () => { for (const x of it(9, () => 1)) throw 'body'; }, () => { for (const x of it(9, null)) break; r.push('ok'); }, () => { for (const x of it(9, 5)) break; }, () => { const [x] = it(9, () => { throw 'close'; }); }]) try { f(); } catch (e) { r.push(e.name || e); } return r + '';",
                "next,next,close,body,TypeError,body,ok,TypeError,close"
            ),
            (
                "const r = []; function it(name) { let i = 0; return {[Symbol.iterator]() { return this; }, next: () => ({value: i++, done: i > 3}), return() { r.push(name); return {}; }}; } function f() { o: for (const x of it('o')) { for (const y of it('i')) { try { if (x == 0) continue o; if (y == 0) continue; if (x == 1) break o; } finally { r.push('f' + x + y); } } } for (const x of it('p')) { try { for (const y of it('q')) return 'v'; } finally { r.push('g'); } } } return f() + ':' + r;",
                "v:f00,i,f10,f11,i,o,q,g,p"
            ),
            (
                "const r = []; function it(close) { return {[Symbol.iterator]() { return this; }, next: () => ({value: 1, done: false}), return: close}; } try { for (const x of it(() => { throw 'close'; })) { try { break; } catch (e) { r.push('inner'); } finally { r.push('f'); } } } catch (e) { r.push('outer' + e); } function* g() { try { yield 1; yield 2; } finally { r.push('gen'); } } for (const x of g()) break; return r + '';",
                "f,outerclose,gen"
            ),
            // Without a prototype `super` fails before its key is converted and after the value.
            (
                "const r = [], k = {toString() { r.push('key'); return 'k'; }}, o = {__proto__: null, f() { for (const g of [() => super[k], () => { super[k] = r.push('v'); }, () => super[k]++, () => super.m()]) try { g(); } catch (e) { r.push(e.name); } }}; o.f(); return r.join();",
                "TypeError,v,TypeError,TypeError,TypeError"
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
        #expect(code(of: function) != nil)
    }

    @Test(
        "Parameter lists with defaults, patterns and a rest run as bytecode",
        arguments: [
            (
                "function (a, b = a + 1, c = b * 2) { return [a, b, c] + ''; }",
                "[f(1), f(1, 5), f(1, undefined, 7), f(1, null), f.length].join('|')",
                "1,2,4|1,5,10|1,2,7|1,,0|1"
            ),
            (
                "function (a, ...r) { return a + ':' + r.length + ':' + r; }",
                "[f(), f(1), f(1, 2, 3), f.length, f.call(null, 1, 2), f.apply(null, [1, 2, 3, 4]), [5, 6].map(f), f.bind(null, 1, 2)(3), new f(7, 8) instanceof f].join('|')",
                "undefined:0:|1:0:|1:2:2,3|1|1:1:2|1:3:2,3,4|5:2:0,5,6,6:2:1,5,6|1:2:2,3|true"
            ),
            (
                "(...r) => r.length",
                "'' + f() + f(1, 2, 3) + [1].map(f)[0] + f(...[1, 2], ...'ab') + [3].reduce(f, 0) + f(...Array(300))",
                "03344300"
            ),
            (
                "function ({a, b = 2}, [c, d] = [3, 4], ...[e, g]) { return [a, b, c, d, e, g] + ''; }",
                "f({a: 1}) + '|' + f({a: 1, b: 9}, [7, 8], 5, 6)",
                "1,2,3,4,,|1,9,7,8,5,6"
            ),
            (
                "function (a = b, b = 1) { return a + b; }",
                "(() => { try { f(); } catch (e) { return e.name + f(1) + f(2, 3); } })()",
                "ReferenceError25"
            ),
            (
                "function (a = a) { return a; }",
                "(() => { try { f(); } catch (e) { return e.name + f(4); } })()",
                "ReferenceError4"
            ),
            (
                "function (a, b = 2, ...r) { return () => a + b + r.length; }",
                "'' + f(1)() + f(1, 2, 3, 4)()",
                "35"
            ),
            (
                "function ({x}, y = x) { return [() => x, () => y].map(g => g()) + ''; }",
                "f({x: 5}) + f({x: 1}, 2)",
                "5,51,2"
            ),
            (
                "function (a = this.n, ...r) { return a + r.length + this.n; }",
                "'' + f.call({n: 2}) + f.call({n: 2}, 1, 2) + new (function (a = 1, ...r) { this.v = a + r.length; })(5, 6, 7).v",
                "447"
            ),
            (
                "function (a = 1) { var a; function b() {} return a + typeof b; }",
                "f() + f(5) + f(undefined)",
                "1function5function1function"
            ),
            ("function (n, sum = 0) { return n ? f(n - 1, sum + n) : sum; }", "f(20)", "210"),
            // A variable of a body with a scope of its own starts without a value.
            (
                "function (name = 'x', load = () => typeof item + name) { var item; [0].forEach(() => load()); if (!item) item = 'set'; return item; }",
                "f() + f()",
                "setset"
            ),
            (
                "function (a = [1, 2], b = a.map(x => x), {c} = {c: 3}) { var count, other; if (count === undefined) count = 0; return count + ':' + other + ':' + c; var c; }",
                "f()",
                "0:undefined:3"
            ),
            // A parameter that a closure holds and the body declares again has no value before its turn.
            (
                "function (width = height, height = 10) { var height; return [1].map(() => width + ':' + height) + ''; }",
                "(() => { try { return f(); } catch (e) { return e.name + f(1) + f(2, 3); } })()",
                "ReferenceError1:102:3"
            ),
            (
                "function (b = b) { var b; (() => b); return b; }",
                "(() => { try { return f(); } catch (e) { return e.name + f(4); } })()",
                "ReferenceError4"
            ),
            (
                "function (a, b) { return ((x, y = x) => x + y)(a) + (({z}) => z)({z: b}) + (([p, q] = [1, 2]) => p + q)(); }",
                "f(1, 5)",
                "10"
            ),
            // The arguments object, and functions that the list makes.
            (
                "function (a, b = arguments) { return b[0] + ':' + b.length + ':' + arguments.length; }",
                "f(4) + '|' + f(1, 2, 3)",
                "4:1:1|undefined:undefined:3"
            ),
            (
                "function (a = 1, ...r) { return arguments.length + ':' + r + ':' + a + ':' + (arguments[0] === a); }",
                "f() + '|' + f(5, 6, 7)",
                "0::1:false|3:6,7:5:true"
            ),
            (
                "function (a, b = 2) { a = 9; arguments[1] = 8; return arguments[0] + ':' + b + ':' + arguments.length; }",
                "f(1) + '|' + f(1, 3)",
                "1:2:1|1:3:2"
            ),
            (
                "function (a, b = () => a, c = () => a = 7) { var before = b(); c(); return before + ':' + a + ':' + b(); }",
                "f(4)",
                "4:7:7"
            ),
            (
                "function (g = () => this.n, ...r) { return g() + r.length + arguments.length; }",
                "f.call({n: 1}, undefined, 2, 3)",
                "6"
            ),
            (
                "function ({cb = () => k} = {}, k = 4) { return cb(); }",
                "f()",
                "4"
            ),
            // The names of the body are apart from those that the list sees.
            (
                "function (p, g = () => p, s = v => p = v) { var p; var first = p; p = 2; s(3); return first + ':' + p + ':' + g(); }",
                "f(1)",
                "1:2:3"
            ),
            (
                "function (a = x, g = () => x) { var x = 5; let y = () => x; return a + ':' + g() + ':' + y() + ':' + x; }",
                "(globalThis.x = 'out', f())",
                "out:out:5:5"
            ),
            (
                "function (p, g = () => p) { function p() { return 'fn'; } return typeof p + ':' + g(); }",
                "f(1)",
                "function:1"
            ),
            (
                "function (a = arguments.length, g = () => arguments[2]) { let arguments = 'own'; return a + ':' + g() + ':' + arguments; }",
                "f(undefined, undefined, 7)",
                "3:7:own"
            ),
            (
                "function (a = () => typeof b) { var b = 1; let c = 2; const h = () => b + c; function k() { return b * 10; } b = 3; return a() + ':' + h() + ':' + k(); }",
                "f()",
                "undefined:5:30"
            ),
            (
                "function (g = () => arguments.length) { var arguments; var t = typeof arguments; arguments = 0; return t + ':' + g() + ':' + arguments; }",
                "f(undefined, 2)",
                "object:2:0"
            ),
            (
                "function (a = () => typeof inner) { { function inner() {} } return a() + ':' + typeof inner; }",
                "f()",
                "undefined:function"
            ),
            (
                "function (a = () => typeof inner) { { function inner() { return 1; } } const g = () => inner(); return a() + ':' + g(); }",
                "f()",
                "undefined:1"
            ),
            (
                "function (a = () => q, q = 1) { var q = 2; try { return a() + ':' + q; } finally { q = 3; } }",
                "f() + '|' + f(undefined, 8)",
                "1:2|8:2"
            ),
            (
                "function (n, g = () => n) { var n; return n > 0 ? f(n - 1) + g() : 0; }",
                "f(4)",
                "10"
            ),
            (
                "function (a = () => v) { for (var v = 0; v < 3; v++) {} var w = [() => v]; return w[0]() + ':' + (() => { try { return a(); } catch (e) { return e.name; } })(); }",
                "f()",
                "3:ReferenceError"
            ),
        ]
    )
    func parameterLists(source: String, use: String, expected: String) throws {
        let context = JSContext()
        let function = try function(source, in: context)
        context.setGlobal("f", value: .object(function))
        #expect(try context.evaluate(use).description == expected)
        #expect(code(of: function) != nil)
    }

    /// A statement that leaves a block in one of the ways that there are.
    private static func completion(_ kind: String, _ mark: String) -> String {
        switch kind {
        case "normal": "log.push('\(mark)');"
        case "throw": "throw '\(mark)';"
        case "return": "return '\(mark)';"
        case "break": "break;"
        case "continue": "continue;"
        case "break outer": "break outer;"
        default: "continue outer;"
        }
    }

    private static let completions = [
        "normal", "throw", "return", "break", "continue", "break outer", "continue outer",
    ]

    // The bodies of functions with two loops and the two blocks `T` and `F` in them. `it` makes an iterator
    // that notes when it is closed.
    private static let nestings = [
        "outer: for (let o = 0; o < 2; o++) { for (let i = 0; i < 2; i++) { try { T } finally { F } log.push('after'); } log.push('done'); }",
        "outer: for (let o = 0; o < 2; o++) { for (let i = 0; i < 2; i++) { try { T } catch (e) { log.push('c' + e); F } finally { log.push('f'); } log.push('after'); } }",
        "outer: for (let o = 0; o < 2; o++) { for (let i = 0; i < 2; i++) { try { try { T } finally { log.push('in'); F } } catch (e) { log.push('c' + e); } finally { log.push('out'); } } }",
        "outer: for (const o of it('o')) { for (const i of it('i')) { try { T } finally { F } log.push('after'); } }",
        "outer: for (let o = 0; o < 2; o++) { for (let i = 0; i < 2; i++) { const c = () => i; try { T } finally { try { F } finally { log.push('ff' + c()); } } } }",
        "outer: for (let o = 0; o < 2; o++) { for (let i = 0; i < 2; i++) { switch (i) { case 0: try { T } finally { log.push('s'); } case 1: try { log.push('one'); } finally { F } } log.push('after'); } }",
    ]

    @Test(
        "Each way out of a try block meets each way out of its finally block",
        arguments: nestings.indices,
        completions
    )
    func finallyBlocks(nesting: Int, first: String) throws {
        let context = JSContext()
        let report = try function(
            """
            f => {
                const log = [];
                const it = name => {
                    let i = 0;
                    return {
                        [Symbol.iterator]() { return this; },
                        next: () => ({value: i++, done: i > 2}),
                        return() { log.push('close ' + name); return {}; }
                    };
                };
                try { log.push('returned ' + f(log, it)); } catch (e) { log.push('threw ' + e); }
                return log.join();
            }
            """,
            in: context
        )
        for second in Self.completions {
            let body = Self.nestings[nesting]
                .split(separator: "T", omittingEmptySubsequences: false)
                .joined(separator: Self.completion(first, "t"))
                .split(separator: "F", omittingEmptySubsequences: false)
                .joined(separator: Self.completion(second, "f"))
            let compiled = try function("function (log, it) { \(body) }", in: context)
            // The evaluator of the syntax tree runs a function with a direct eval, and shares no code with
            // the compiler.
            let evaluated = try function("function (log, it) { eval(''); \(body) }", in: context)
            let result = try context.interpreter.invoke(report, this: .undefined, [.object(compiled)])
            let expected = try context.interpreter.invoke(report, this: .undefined, [.object(evaluated)])
            #expect(result.description == expected.description, "\(first), then \(second)")
            #expect(code(of: evaluated) == nil)
            #expect(code(of: compiled) != nil)
        }
    }

    @Test("A budget that runs out and an interruption run no catch or finally block and close no iterator")
    func uncatchable() throws {
        let source = """
            var log = [];
            function spin() { for (;;) ; }
            function guarded() {
                const closing = {[Symbol.iterator]() { return this; }, next: () => ({value: 1}), return() { log.push('close'); }};
                for (const x of closing) {
                    try { try { spin(); } catch (e) { log.push('catch'); } finally { log.push('inner'); } } finally { log.push('outer'); }
                    break;
                }
            }
            """
        let limited = JSContext(limits: .init(maximumSteps: 2000))
        try limited.evaluate(source)
        #expect(throws: JSError.budgetExceeded("maximumSteps reached")) { try limited.evaluate("guarded()") }
        #expect(try limited.evaluate("log.length").description == "0")
        // The blocks of the function run again when a call of it throws an error that a script can see.
        #expect(
            try limited.evaluate("spin = () => { throw 1; }; try { guarded(); } catch {} log.join()")
                .description
                == "catch,inner,outer,close"
        )

        let interrupted = JSContext()
        try interrupted.evaluate(source)
        let stop: @Sendable () -> Bool = { true }
        interrupted.withInterruptionCheck(stop) {
            #expect(throws: JSError.budgetExceeded("execution interrupted")) {
                try interrupted.evaluate("guarded()")
            }
        }
        #expect(try interrupted.evaluate("log.length").description == "0")
        #expect(interrupted.interpreter.executionState.pointee.frame == nil)
        #expect(interrupted.interpreter.executionState.pointee.callDepth == 0)
    }

    @Test("An error passes through finally blocks to the host as what it was", arguments: [false, true])
    func errorsBehindFinally(redacted: Bool) throws {
        let context = JSContext(limits: .init(), redactThrownValues: redacted)
        let deny = context.interpreter.makeBuiltin("deny", 0) { _, _, _, _ in
            throw JSHostException("SecurityError", "Access denied")
        }
        context.setGlobal("deny", value: .object(deny))
        try context.evaluate(
            """
            var log = [];
            function guarded(f) {
                for (let i = 0; ; i++) {
                    try { try { return f(); } finally { log.push('inner'); } } finally { log.push('outer'); }
                }
            }
            function nothing(f) { return f(); }
            """
        )
        func failure(_ source: String) -> String {
            do {
                return try context.evaluate(source).description
            } catch {
                return "\(type(of: error)): \(error)"
            }
        }
        for thrower in ["deny", "() => null.x", "() => { throw new RangeError('r'); }", "() => { throw 5; }"]
        {
            let direct = failure("nothing(\(thrower))")
            #expect(failure("guarded(\(thrower))") == direct, "\(thrower)")
        }
        let log = Array(repeating: "inner,outer", count: 4).joined(separator: ",")
        #expect(try context.evaluate("log.join()").description == log)
        #expect(failure("guarded(deny)").hasPrefix("JSHostException"))
        #expect(failure("guarded(() => null.x)").hasPrefix("JSError: TypeError"))
        // A script that catches the error behind the blocks gets one value for it.
        #expect(
            try context.evaluate("try { guarded(deny); } catch (e) { e.name + ':' + e.message }").description
                == "SecurityError:Access denied"
        )
    }

    @Test("A finally block that a jump leaves gives up the error that entered it")
    func abandonedErrors() throws {
        let context = JSContext()
        let result = try context.evaluate(
            """
            function f(n) {
                const log = [];
                for (let i = 0; i < n; i++) {
                    try { if (i % 2) throw new TypeError('t' + i); log.push(i); } finally { if (i % 2) continue; log.push('f' + i); }
                }
                try { try { null.x; } finally { log.push('last'); } } catch (e) { log.push(e.name); }
                return log.join();
            }
            f(4) + '|' + f(2)
            """
        )
        #expect(result.description == "0,f0,2,f2,last,TypeError|0,f0,last,TypeError")
        #expect(context.interpreter.pendingErrors.isEmpty)
    }

    @Test("An error that a finally block throws again keeps the frames of where it began")
    func traceBehindFinally() throws {
        let context = JSContext()
        context.enableSourceTracking()
        #expect(throws: JSError.self) {
            try context.evaluate(
                """
                function thrower() { null.x; }
                function quiet() { try { throw 1; } catch {} }
                function guarded() { try { thrower(); } finally { quiet(); } }
                guarded();
                """,
                sourceName: "finally.js"
            )
        }
        #expect(context.takeExceptionDetails()?.frames.compactMap(\.functionName) == ["thrower", "guarded"])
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

    @Test(
        "Each form of a function has instructions or a reason to have none",
        arguments: [
            ("function () {}", nil), ("() => this", nil), ("{m() { return super.m; }}.m", nil),
            ("class { constructor() { this.a = 1; } }", nil), ("class {}", nil),
            ("function () { return new.target; }", nil), ("function () { return () => new.target; }", nil),
            ("function (t) { return t`a${1}`; }", nil), ("function () { return import('a'); }", nil),
            ("function () { return delete a; }", nil), ("function () { return class { #a = 1; }; }", nil),
            ("function (B) { class C extends B { [B.k]() { return C; } } return C; }", nil),
            ("function () { return async () => { await 1; }; }", nil),
            ("function () { return function* () { yield 1; }; }", nil),
            ("class extends Object {}", nil), ("class extends Object { constructor() { super(); } }", nil),
            ("class extends Object { constructor() { const f = () => super(); f(); } }", nil),
            ("class extends Object { constructor() { super(); eval('1'); } }", .directEval),
            ("async function () {}", nil), ("async (a = 1) => { for (const b of await a) await b; }", nil),
            ("async (a) => { for await (const b of a); }", nil),
            ("async () => { await using a = null; }", nil), ("async () => eval('1')", .directEval),
            ("function* () {}", nil), ("function* (a = 1) { const [b] = yield* a; return b; }", nil),
            ("function* () { eval('1'); }", .directEval), ("async function* () {}", nil),
            ("function () { return eval('1'); }", .directEval),
            ("function () { return (eval)('1'); }", .directEval),
            ("function () { return ((eval))('1'); }", .directEval),
            ("function (a = eval('1')) { return a; }", .directEval),
            ("function () { return () => eval('1'); }", .directEval),
            ("function () { const e = eval; return e('1'); }", nil),
            ("function () { return eval; }", nil),
            ("function () { return eval?.('1'); }", nil),
            ("function () { return (0, eval)('1'); }", nil),
            ("function () { return eval.call(null, '1'); }", nil),
            ("function () { return eval`1`; }", nil),
            ("function () { return new eval('1'); }", nil),
            ("function (o) { with (o) return a; }", nil),
            ("function (o) { using a = o; }", nil), ("function (l) { for (using a of l); }", nil),
        ] as [(String, JSEvaluatorReason?)]
    )
    func forms(source: String, reason: JSEvaluatorReason?) throws {
        let context = JSContext()
        let function = try function(source, in: context)
        let node = try #require(function.scriptFunction).node.takeUnretainedValue()
        var found: JSEvaluatorReason?
        do {
            _ = try JSBytecodeCompiler.compile(
                node,
                stackLimit: context.interpreter.executionState.pointee.stackLimit
            )
        } catch JSBytecodeCompiler.Failure.unsupported(let reason) { found = reason }
        #expect(found == reason)
    }

    @Test(
        "with statements compile to bytecode and preserve Proxy, unscopables, receiver, delete, async, and unwind rules"
    )
    func withBytecodeSemantics() throws {
        let context = JSContext()
        let result = try context.evaluate(
            """
            (() => {
                // Plain object read/write/shadow/update + delete
                var x = 10, sum = 0;
                const box = { a: 1, b: 2, x: 5 };
                with (box) {
                    a = a + 1;
                    sum += a + b + x;
                    delete x;
                    sum += x;
                }
                if (sum !== 19 || 'x' in box || x !== 10) return 'plain:' + sum + ':' + ('x' in box) + ':' + x;

                // Bare call passes with-object as receiver, including from nested arrow function
                const recv = {
                    v: 7,
                    read() { return this === recv ? this.v : -1; },
                };
                let got = 0;
                with (recv) {
                    const f = () => read();
                    got = read() * 10 + f();
                }
                if (got !== 77) return 'recv:' + got;

                // Proxy has + Symbol.unscopables observation order
                const events = [];
                const target = {
                    p: 4,
                    hidden: 99,
                    [Symbol.unscopables]: { hidden: true },
                };
                const proxy = new Proxy(target, {
                    has(t, k) {
                        events.push('has:' + String(k));
                        return Reflect.has(t, k);
                    },
                    get(t, k, r) {
                        events.push('get:' + String(k));
                        return Reflect.get(t, k, r);
                    },
                });
                const hidden = 42;
                let proxySum = 0;
                with (proxy) {
                    proxySum = p + hidden;
                }
                if (proxySum !== 46) return 'proxySum:' + proxySum;
                const hasP = events.filter(e => e === 'has:p').length;
                if (hasP !== 2) return 'hasP:' + hasP + ':' + events.join(',');

                // Deleting a with-object property during Symbol.unscopables must not read outer scope
                {
                    let outerX = 100;
                    const delObj = { outerX: 1 };
                    Object.defineProperty(Object.prototype, Symbol.unscopables, {
                        configurable: true,
                        get() {
                            delete delObj.outerX;
                            delete Object.prototype[Symbol.unscopables];
                            return undefined;
                        },
                    });
                    try {
                        with (delObj) {
                            outerX += 5;
                        }
                    } finally {
                        delete Object.prototype[Symbol.unscopables];
                    }
                    if (!Number.isNaN(delObj.outerX) || outerX !== 100) {
                        return 'unscopableDel:' + delObj.outerX + ':' + outerX;
                    }
                }

                // Dynamic Symbol.unscopables on prototype chain, null-prototype target, read-only write, and pooled scope reuse
                {
                    const proto = { tag: 'proto' };
                    const child = Object.create(proto);
                    child.v = 1;
                    let tag = 'outer', sumProto = 0, ro = 0;
                    Object.defineProperty(child, 'locked', { value: 5, writable: false });
                    const constOuter = 7;
                    let constThrew = false;
                    for (let i = 0; i < 4; i++) {
                        if (i === 2) proto[Symbol.unscopables] = { tag: true };
                        with (child) {
                            sumProto += tag === 'proto' ? 1 : 10;
                            locked = 99;
                            ro = locked;
                            try { constOuter = 123; } catch (e) { constThrew = e instanceof TypeError; }
                        }
                    }
                    if (sumProto !== 22 || ro !== 5 || constOuter !== 7 || !constThrew) {
                        return 'protoUnscop:' + sumProto + ':' + ro + ':' + constOuter + ':' + constThrew;
                    }
                    const bare = Object.assign(Object.create(null), { n: 2 });
                    let acc = 0;
                    with (bare) { acc += n; n = 4; acc += n; }
                    if (acc !== 6 || bare.n !== 4) return 'nullProto:' + acc + ':' + bare.n;
                    // Verify pooled with scopes drop object references and still allow parent mutations
                    let outerSum = 0;
                    for (let i = 0; i < 5; i++) {
                        const tmp = { k: i };
                        with (tmp) { outerSum += k; }
                    }
                    if (outerSum !== 10) return 'poolWith:' + outerSum;
                }

                // Unwinding via break, continue, return, and throw
                let out = 0;
                function testUnwind(mode) {
                    const scope = { k: 3 };
                    for (let i = 0; i < 3; i++) {
                        with (scope) {
                            if (mode === 'break') { out += k; break; }
                            if (mode === 'continue' && i === 1) { out += 100; continue; }
                            if (mode === 'return') return k + i;
                            if (mode === 'throw') throw new Error('boom:' + k);
                            out += k;
                        }
                    }
                    return out;
                }
                if (testUnwind('break') !== 3) return 'break';
                out = 0;
                if (testUnwind('continue') !== 106) return 'continue:' + out;
                if (testUnwind('return') !== 3) return 'return';
                let caught = '';
                try { testUnwind('throw'); } catch (e) { caught = e.message; }
                if (caught !== 'boom:3') return 'throw:' + caught;

                // instanceof edge cases
                class Base {}
                class Sub extends Base {}
                class Custom { static [Symbol.hasInstance](v) { return v === 'yes'; } }
                const Bound = Base.bind(null);
                const sub = new Sub();
                const inst = [
                    sub instanceof Base,
                    sub instanceof Sub,
                    new Base() instanceof Sub,
                    sub instanceof Bound,
                    'yes' instanceof Custom,
                    new Proxy(sub, {}) instanceof Base,
                    42 instanceof Base,
                ].join(',');
                if (inst !== 'true,true,false,true,true,true,false') return 'inst:' + inst;

                // Proxy invariants with plain/non-plain targets
                const sealed = Object.defineProperty({}, 'fixed', { value: 1, writable: false, configurable: false });
                const okProxy = new Proxy({ a: 1, b: 2 }, {
                    has(t, k) { return k === 'a' ? false : Reflect.has(t, k); },
                    get(t, k, r) { return k === 'a' ? 9 : Reflect.get(t, k, r); },
                    set(t, k, v) { t[k] = v; return true; },
                });
                if (('a' in okProxy) !== false || okProxy.a !== 9) return 'okProxy';
                let proxyErr = false;
                try {
                    const badProxy = new Proxy(sealed, { has() { return false; } });
                    void ('fixed' in badProxy);
                } catch { proxyErr = true; }
                if (!proxyErr) return 'sealedHas';

                // Reflect error messages on non-object
                let reflectErr = '';
                try { Reflect.get(1, 'a'); } catch (e) { reflectErr = e.message; }
                if (!reflectErr.includes('Reflect.get')) return 'reflectErr:' + reflectErr;

                // AsyncFunction with `with` + await
                const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
                const fn = new AsyncFunction('scope', 'with (scope) { const v = await Promise.resolve(n); return v + m; }');
                fn({ n: 30, m: 12 }).then(v => { globalThis.__withAsyncRes = v; });

                // yield* delegation over generators and custom iterator
                function* inner(n) { for (let i = 0; i < n; i++) yield i; return n; }
                function* outer() { return (yield* inner(4)) + (yield* inner(3)); }
                let gSum = 0;
                const g = outer();
                let step = g.next();
                while (!step.done) { gSum += step.value; step = g.next(); }
                if (gSum !== 9 || step.value !== 7) return 'gen:' + gSum + ':' + step.value;

                return 'ok';
            })()
            """
        )
        #expect(result.description == "ok")
        _ = try context.performMicrotaskCheckpoint()
        #expect(try context.evaluate("globalThis.__withAsyncRes").description == "42")
    }

    @Test(
        "A name keeps its value when the call that would give it another one throws",
        arguments: [
            ("x = fails();", "[1]"), ("x = o.fails();", "'text'"), ("x ||= fails();", "''"),
            ("x &&= fails();", "{}"), ("x = 0 || fails();", "[1]"), ("x = (0, fails());", "'t'"),
            ("x = start ? fails() : 0;", "[1]"), ("try { x = fails(); } finally { seen = x; }", "[1]"),
        ]
    )
    func failedAssignments(statement: String, start: String) throws {
        let context = JSContext()
        // A function that has run before is entered in another way than at its first call.
        let result = try context.evaluate(
            """
            (function () {
                const start = \(start), o = {fails() { throw 1; }};
                function fails() { throw 1; }
                function run() { let x = start, seen = start; try { \(statement) } catch {} return x === start && seen === start; }
                return run() + ',' + run();
            })()
            """
        )
        #expect(result.description == "true,true")
    }

    @Test(
        "Declarations, for-in, delete and keys follow the rules of the language in both engines",
        arguments: [
            // A function in a block declares no variable where a later declaration has its name.
            (
                "{ function f() {} } const f = 1; try { (() => { f = 2; })(); } catch (e) { return e.name; } return f;",
                "TypeError"
            ),
            ("try { f; } catch (e) { return e.name; } { function f() {} } let f = 1;", "ReferenceError"),
            ("{ function f() { return 1; } } { { function f() { return 2; } } let f = 3; } return f();", "1"),
            ("var v; { { function v() {} } let v = 1; } return typeof v;", "undefined"),
            ("var r = typeof g; { function g() {} } return r + typeof g;", "undefinedfunction"),
            ("if (true) { function h() {} } class h {} return typeof h + (() => h)().name;", "functionh"),
            // It does declare one beside a catch parameter that is a plain name.
            ("try { throw 1; } catch (e) { { function e() {} } } return typeof e;", "function"),
            ("try { throw 1; } catch ({e}) { { function e() {} } } return typeof e;", "undefined"),
            // A function in a clause of a switch gives the variable its value where it is declared.
            (
                "var r = typeof f; switch (1) { case 0: function f() {} case 1: r += typeof f; break; } return r + typeof f;",
                "undefinedfunctionundefined"
            ),
            (
                "const k = []; for (var i = 0; i < 2; i++) { k.push(typeof b); switch (2) { default: function b() {} } } return k + typeof b;",
                "undefined,functionfunction"
            ),
            (
                "switch (0) { case 0: break; function f() {} } switch (0) { case 0: function g() {} } return typeof f + typeof g;",
                "undefinedfunction"
            ),
            // The length of an array hides the same name of the objects behind it.
            (
                "const k = []; for (const n in Object.setPrototypeOf([], {length: 1, d: 1})) k.push(n); for (const n in Object.setPrototypeOf({e: 1}, Object.setPrototypeOf([], {length: 1, d: 1}))) k.push(n); return k.join();",
                "d,e,d"
            ),
            // `delete` of an optional chain deletes, or does nothing without an object.
            (
                "const o = {a: {b: 1}, c: 1}, n = null; return [delete o?.a?.b, delete n?.a, delete n?.a.b, delete o?.c, JSON.stringify(o)].join();",
                "true,true,true,true,{\"a\":{}}"
            ),
            // A member of null or undefined fails before its key is converted.
            (
                "let log = ''; const k = {toString() { log += 'called'; return 'k'; }}; for (const f of [() => null[k], () => { undefined[k] = 1; }, () => { null[k]++; }, () => delete null[k]]) try { f(); } catch (e) { log += e.name; } return log;",
                "TypeErrorTypeErrorTypeErrorTypeError"
            ),
            // The targets of a chain of assignments are found in order, before the value.
            (
                "let o = {}, first = o; o.a = o.b = (o = {c: 1}); return JSON.stringify([first, o]);",
                "[{\"b\":{\"c\":1},\"a\":{\"c\":1}},{\"c\":1}]"
            ),
            (
                "let o = {}, k = 'x'; o[k] = o[k = 'y'] = o.z = k; return JSON.stringify(o);",
                "{\"z\":\"y\",\"y\":\"y\",\"x\":\"y\"}"
            ),
            (
                "const log = [], o = new Proxy({}, {set(t, k, v) { log.push(k + '=' + v); return true; }}); let n = 0; const key = () => 'k' + n++; o[key()] = o.m = o[key()] = key(); return log.join();",
                "k1=k2,m=k2,k0=k2"
            ),
            (
                "class C { #p = 0; q; r; set(v) { return this.#p = this.q = this.r = v; } get() { return [this.#p, this.q, this.r].join(); } } const c = new C; return c.set(4) + ':' + c.get();",
                "4:4,4,4"
            ),
            // `super` reads and writes with the receiver of the method.
            (
                "const p = {a: 1, get g() { return this.id; }, set s(v) { this.seen = v; }, m(x) { return this.id + x; }}; const o = {__proto__: p, id: 7, f() { let k = 'a'; super.s = super.g; super.b = super[k] = super.a + 1; return [super.a, super.m(1), super[(k = 'm', k)](2), super.m?.(3), super.z?.(4), (() => super.m(5))(), this.a, this.b, this.seen].join(); }}; return o.f();",
                "1,8,9,10,,12,2,2,7"
            ),
            (
                "const o = {__proto__: {a: 1}, f() { const r = [super.a++, ++super.a, super.a--, super.a += 4, super.z ??= 5, super.a &&= 6]; [super.p, super['q']] = [7, 8]; ({x: super.x, ...super.r} = {x: 9, y: 1}); let s = 0; for (super.v of [1, 2]) s += this.v; return [r, s, this.a, this.p, this.q, this.x, this.r.y].join(); }}; return o.f();",
                "1,2,1,5,5,6,3,6,7,8,9,1"
            ),
            (
                "let n = 0; const o = {f() { for (const g of [() => { delete super[n++]; }, () => { delete super.a; }]) try { g(); } catch (e) { n += e.name; } return n; }}; return o.f();",
                "1ReferenceErrorReferenceError"
            ),
            // The prototype is found before the value and after the key.
            (
                "const log = [], o = {__proto__: {set a(v) { log.push('old' + v); }}, f() { super.a = (Object.setPrototypeOf(o, {}), 1); const key = () => (Object.setPrototypeOf(o, {b: 'new'}), 'b'); return super[key()]; }}; return o.f() + log;",
                "newold1"
            ),
            (
                "function F(a) { let b = a; this.r = [new.target === F, (() => new.target === F)(), b].join(); } const o = {}; F.call(o, 1); class G {} return new F(2).r + ':' + o.r + ':' + Reflect.construct(F, [3], G).r;",
                "true,true,2:false,false,1:false,false,3"
            ),
            (
                "function f(a = new.target, ...rest) { return {r: [a === f, rest, typeof new.target].join()}; } return new f(void 0, 1, 2).r + ':' + f(1).r;",
                "true,1,2,function:false,,undefined"
            ),
            (
                "const seen = [], tag = (s, ...v) => { seen.push(s); return s.raw.join('|') + v.join(); }; let x = 1; const o = {n: 3, t(s, v) { return this.n + s[0] + v; }}; let r = ''; for (let i = 0; i < 2; i++) r += tag`a${x}\\n${x = 5}`; return [r, seen[0] === seen[1], Object.isFrozen(seen[0]), o.t`b${4}`, tag``].join();",
                "a|\\n|1,5a|\\n|5,5,true,true,3b4,"
            ),
            (
                "const log = [], chain = (s, v) => { log.push(s[0] + v); return chain; }; chain`a${1}``b``${2}`; try { log.missing`${log.push('c')}`; } catch (e) { log.push(e.name); } return log.join();",
                "a1,bundefined,2,c,TypeError"
            ),
            // `delete` removes no declared name.
            (
                "let a = 1; var b; globalThis.made = 1; const c = () => a; return [delete a, delete b, delete made, typeof made, delete missing, delete arguments, delete c, a].join();",
                "false,false,true,undefined,true,false,false,1"
            ),
            // A call is a target that runs and then fails.
            (
                "const log = [], f = () => { log.push('f'); return {}; }; for (const g of [() => { f() = log.push('no'); }, () => { f() += 1; }, () => f()++, () => { for (f() of [1]) ; }]) try { g(); } catch (e) { log.push(e.name); } return log.join();",
                "f,ReferenceError,f,ReferenceError,f,ReferenceError,f,ReferenceError"
            ),
            (
                "class C { #x = 1; #y; r(o) { let p = this; [p.#x, p, this.#y] = [5, o, 6]; ({a: this.#y = 9} = {}); const r = [this.#x, o.#x, this.#y]; for (this.#y of [7, 8]) ; return [...r, this.#y, #x in this, #x in {}].join(); } } return new C().r(new C());",
                "5,1,9,8,true,false"
            ),
            (
                "let log = ''; const p = import({toString() { log += 'key'; throw 1; }}); p.catch(() => {}); try { import(missing); } catch (e) { log += e.name; } return (p instanceof Promise) + log;",
                "truekeyReferenceError"
            ),
            // Copies of an object leave its private elements out, and only the class sees them.
            (
                "class C { #x = 1; p = 2; #m() {} static has(o) { return #x in o; } } const o = new C, copies = [{...o}, Object.assign({}, o)]; return [C.has(o), copies.map(C.has), Reflect.ownKeys(o), JSON.stringify(o), Object.keys(copies[0])].join();",
                "true,false,false,p,{\"p\":2},p"
            ),
            // Freezing keeps private fields writable, and an object that is not extensible can gain them.
            (
                "class Same { constructor(o) { return o; } } class C extends Same { #x = 1; static next(o) { return ++o.#x; } } const log = []; for (const o of [Object.freeze({}), Object.freeze([1]), new Proxy({}, {})]) { new C(o); log.push(C.next(o), C.next(o)); try { new C(o); } catch (e) { log.push(e.name); } } class D { #x = 1; next() { return ++this.#x; } } const d = Object.freeze(new D); return [...log, d.next(), d.next(), Object.isFrozen(d)].join();",
                "2,3,TypeError,2,3,TypeError,2,3,TypeError,2,3,true"
            ),
            // A private element of a proxy is not one of its target and runs no trap.
            (
                "const log = [], target = {}, p = new Proxy(target, new Proxy({}, {get(t, k) { log.push(k); }})); class C extends (function (o) { return o; }) { #x = 1; static read(o) { return #x in o && o.#x; } } new C(p); return [C.read(p), C.read(target), log.length].join();",
                "1,false,0"
            ),
            // An array with a private field is still an array.
            (
                "class L extends Array { #n = 0; add(v) { this.push(v); return this.#n += v; } } const l = new L; let r = 0; for (let i = 0; i < 4; i++) r = l.add(i); const other = l.map(v => v * 2); return [r, l.length, l, other.add(1), other.length, Object.keys(l)].join();",
                "6,4,0,1,2,3,1,5,0,1,2,3"
            ),
            // Each evaluation of a class has private names of its own, also for one object.
            (
                "const M = B => class extends B { #x; constructor(v, ...r) { super(...r); this.#x = v; } get() { return this.#x; } set(v) { this.#x = v; } }; const A = M(Object), B = M(A), b = new B(1, 2), g = A.prototype.get, r = []; for (let i = 0; i < 3; i++) { b.set(b.get() + 1); A.prototype.set.call(b, g.call(b) * 2); r.push(b.get(), g.call(b)); } try { b.get.call(new A(1)); } catch (e) { r.push(e.name); } return r.join();",
                "2,4,3,8,4,16,TypeError"
            ),
            // Private names that are long or not ASCII, and one that hides another.
            (
                "class C { #aPrivateNameThatIsLong = 1; #aPrivateNameThatIsLonger = 2; #é = 3; #x = 4; read() { const outer = this; return new class { #x = 5; read() { return [++outer.#aPrivateNameThatIsLong, outer.#aPrivateNameThatIsLonger, outer.#é, this.#x, #x in outer].join(); } }().read(); } } return new C().read();",
                "2,2,3,5,false"
            ),
            (
                "const r = []; class C { #m() {} get #g() { return 1; } set #s(v) {} static #f = 1; run(f) { try { f(this); r.push('ran'); } catch (e) { r.push(e.name); } } go() { this.run(o => o.#m = 1); this.run(o => o.#g = 1); this.run(o => o.#s); this.run(o => o.#g++); this.run(o => o.#f); this.run(() => null.#m); this.run(() => #m in 1); this.run(o => o.#s = o.#g); } } new C().go(); return r.join();",
                "TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,ran"
            ),
            // The parts of a class run in order, with its name without a value until the end.
            (
                "const log = [], k = n => (log.push(n), n); let early; class C extends (log.push('h'), Object) { [k('a')]() {} static [k('b')] = log.push('field'); [k('c')] = log.push('own'); static { log.push(typeof C); } static get [(early = () => C, k('d'))]() { return 1; } } log.push(early() === C); new C; for (const f of [() => { class D extends D {} }, () => { class D { [D.a]() {} } }]) try { f(); } catch (e) { log.push(e.name); } return log.join();",
                "h,a,b,c,d,field,function,true,own,ReferenceError,ReferenceError"
            ),
            // A class is strict in a function that is not, and only the class.
            (
                "const o = Object.freeze({a: 1}), r = [], f = () => 1; for (let i = 0; i < 2; i++) { o.a = 2; try { (class { [(f(), o.a = 3, 'k')]() {} }); } catch (e) { o.a = 4; r.push(e.name); } finally { o.a = 5; } try { (class extends (o.a = 3, Object) {}); } catch (e) { r.push(e.name); } o.a = 6; } return r.join() + o.a;",
                "TypeError,TypeError,TypeError,TypeError1"
            ),
            // A class that fails leaves the names around it as they were.
            (
                "let x = 1, r = []; const fail = () => { throw 'e'; }; for (const f of [() => { x = class { [fail()]() {} }; }, () => { x = class extends fail() {}; }, () => { x = class { static a = fail(); }; }, () => { x = class { static { fail(); } }; }, () => { x = class { static #a = 1; static { this.#a = fail(); } }; }]) try { f(); } catch (e) { r.push(e + x); } return r.join();",
                "e1,e1,e1,e1,e1"
            ),
            (
                "let n = 1; const r = n + (class { static [n = 'z'] = 1; }).z + n; const f = (a, b, c) => a + new b().m() + c; return r + f(1, class { m() { return 2; } }, 3);",
                "2z6"
            ),
            // Fields get their own values, define instead of assign, and stop at the first error.
            (
                "let n = 0; class P { set v(x) { n += 100; } } class C extends P { v = 1; a = []; b = -1; c; ['d'] = () => 1; #e = () => 2; e() { return this.#e.name; } } const x = new C, y = new C; class F { a = n++; b = (() => { throw 1; })(); c = n++; } try { new F; } catch {} return [x.v, x.a !== y.a, x.b, 'c' in x, x.d.name, x.e(), n].join();",
                "1,true,-1,true,d,#e,1"
            ),
            // Names of classes and members.
            (
                "const A = class { static m() {} get g() { return 1; } static #p() {} static p() { return this.#p.name; } ['c' + 1]() {} static s = class {}; }, d = (o, k) => Object.getOwnPropertyDescriptor(o, k); return [A.name, A.m.name, d(A.prototype, 'g').get.name, A.p(), A.prototype.c1.name, A.s.name, (class {}).name === '', (class { static name = 'own'; }).name, Object.getOwnPropertyNames(class B { static z() {} })].join();",
                "A,m,get g,#p,c1,s,true,own,length,name,prototype,z"
            ),
            // `super()` gives the constructor of a derived class its `this`, with every kind of argument.
            (
                "class P { constructor(a, b) { this.a = a; this.b = b; this.t = new.target.name; } m() { return 'm' + this.a; } } const show = f => { try { const o = f(); return Object.entries(o).map(e => e.join('')).join('') || typeof o; } catch (e) { return e.name ?? e; } }; return [() => new class A extends P { constructor(x) { super(x, x + 1); this.c = this.a + this.b; } }(1), () => new class B extends P {}(1, 2, 3), () => new class C extends class D extends P {} { e = this.a; }(4), () => new class E extends P { constructor(...r) { super(0, ...r); } }(5, 6), () => new class F extends P { constructor() { const r = super(...arguments); r.same = r === this; } }(7), () => Reflect.construct(class extends P {}, [8], class G {}), () => new ((class H extends P { constructor(a) { super(a); } }).bind(null, 9))()].map(show).join();",
                "a1b2tAc3,a1b2tB,a4btCe4,a0b5tE,a7btFsametrue,a8btG,a9btH"
            ),
            // Without `this`, and when it is bound again, a constructor fails. What it returns is checked by its caller.
            (
                "class P { constructor(a, b) { this.a = a; this.b = b; this.t = new.target.name; } m() { return 'm' + this.a; } } const show = f => { try { const o = f(); return Object.entries(o).map(e => e.join('')).join('') || typeof o; } catch (e) { return e.name ?? e; } }; const log = []; const all = [() => new class extends P { constructor() { this.x = 1; super(); } }, () => new class extends P { constructor() {} }, () => new class extends P { constructor() { super.m(); } }, () => new class extends P { constructor() { super(log.push('one')); super(log.push('two')); } }, () => new class extends P { constructor() { super(1); return 1; } }, () => new class extends P { constructor() { return 1; } }, () => new class extends P { constructor() { return {k: 1}; } }, () => new class extends P { constructor() { try { return 1; } catch { log.push('caught'); } finally { log.push('last'); } } }, () => new class extends P { constructor() { try { return; } catch { return {}; } } }, () => new class R extends P { constructor() { try { return 1; } finally { super(3); return; } } }]; return all.map(show).join() + log;",
                "ReferenceError,ReferenceError,ReferenceError,ReferenceError,TypeError,TypeError,k1,TypeError,ReferenceError,a3btRone,two,last"
            ),
            // Arrow functions and `finally` blocks can call `super()` for their constructor.
            (
                "class P { constructor(a, b) { this.a = a; this.b = b; this.t = new.target.name; } m() { return 'm' + this.a; } } const show = f => { try { const o = f(); return Object.entries(o).map(e => e.join('')).join('') || typeof o; } catch (e) { return e.name ?? e; } }; let kept; const all = [() => new class A extends P { constructor() { const r = (() => () => super(1, new.target.name))()(); this.s = r === this; } }, () => new class B extends P { constructor() { let e; const f = () => this; try { f(); } catch (x) { e = x.name; } super(2); this.e = e; this.s = f() === this; } }, () => new class C extends P { constructor() { const f = () => super(3); f(); f(); } }, () => new class D extends P { constructor() { kept = () => super(4); return {q: 1}; } }, () => kept(), () => kept(), () => new class E extends P { f = 5; constructor(x = (() => super(6))()) { try { throw 1; } catch {} finally { this.g = this.f; } } }, () => new class F extends P { constructor() { try { throw 1; } catch {} finally { super(7); } } }]; return all.map(show).join();",
                "a1bAtAstrue,a2btBeReferenceErrorstrue,ReferenceError,q1,a4btD,ReferenceError,a6btEf5g5,a7btF"
            ),
            // The superclass is read before the arguments and checked after them.
            (
                "const show = f => { try { const o = f(); return Object.entries(o).map(e => e.join('')).join('') || typeof o; } catch (e) { return e.name ?? e; } }; const log = []; class P { constructor(v) { this.p = v; } } class Q { constructor(v) { this.q = v; } } class A extends P { constructor(f) { super(f()); } } const change = to => () => (Object.setPrototypeOf(A, to), log.push('argument')); return [() => new A(change(Q)), () => new A(change(() => 1)), () => new A(change(null)), () => new A(change(P)), () => new class extends null { constructor() { super(log.push('null')); } }, () => new class extends null {}, () => new class extends null { constructor() { return Object.create(new.target.prototype); } }].map(show).join() + log;",
                "p1,q2,TypeError,TypeError,TypeError,TypeError,objectargument,argument,argument,argument,null"
            ),
            // A failed `super()` leaves nothing behind, and fields run once it has worked.
            (
                "const show = f => { try { const o = f(); return Object.entries(o).map(e => e.join('')).join('') || typeof o; } catch (e) { return e.name ?? e; } }; const log = []; let n = 0; class P { constructor() { if (n++ % 2 === 0) throw 'p' + n; } } class A extends P { x = log.push('field'); constructor() { try { super(); } catch (e) { log.push(e); super(); } } } class B extends P { y = (() => { throw 'y'; })(); constructor() { n = 1; try { super(); } catch (e) { log.push(e, this instanceof B); } } } class C extends P { constructor() { n = 0; try { super(...[1, 2]); } finally { log.push('finally'); } } } return [() => new A(), () => new B(), () => new C()].map(show).join() + log;",
                "x2,object,p1p1,field,y,true,finally"
            ),
            // Subclasses of built-ins and of functions that return an object.
            (
                "class L extends Array { constructor(n) { super(n); this.push(1); } } class M extends Map { constructor(e) { super(e); } get(k) { return super.get(k) ?? 'none'; } } class E extends TypeError {} function F() { return {f: 1}; } class G extends F { g = 2; constructor() { super(); this.h = 3; } } const l = new L(2), m = new M([[1, 2]]), e = new E('text', {cause: 4}), g = new G(); return [l.length, l instanceof L, l.map(x => x) instanceof L, m.get(1), m.get(2), e.message, e.cause, e instanceof E, g.f + g.g + g.h, g instanceof G].join();",
                "3,true,true,2,none,text,4,true,6,false"
            ),
            // Resources are disposed of on every way out of their scope, the last one first.
            (
                "const log = [], make = (n, e) => ({n, [Symbol.dispose]() { log.push('-' + n); if (e) throw e; }}), show = v => v instanceof SuppressedError ? '(' + show(v.error) + ' ' + show(v.suppressed) + ')' : v.name ?? v, run = f => { try { log.push('=' + f()); } catch (e) { log.push('!' + show(e)); } }; run(() => { using a = make('a'), b = null; using c = make('c'); log.push('body'); return a.n + b + c.n; }); run(() => { for (let i = 0; i < 4; i++) { using a = make(i); if (i === 1) continue; if (i === 2) break; log.push('i' + i); } log.push('after'); for (const x of [5, 6]) { using a = make(x); return 'r' + a.n; } }); run(() => { let f; { using a = make('a'); f = () => a.n; } return f(); }); return log.join();",
                "body,-c,-a,=anullc,i0,-0,-1,-2,after,-5,=r5,-a,=a"
            ),
            // An error of a disposal hides an earlier one but keeps it, and replaces any other way out.
            (
                "const log = [], make = (n, e) => ({n, [Symbol.dispose]() { log.push('-' + n); if (e) throw e; }}), show = v => v instanceof SuppressedError ? '(' + show(v.error) + ' ' + show(v.suppressed) + ')' : v.name ?? v, run = f => { try { log.push('=' + f()); } catch (e) { log.push('!' + show(e)); } }; run(() => { using a = make('a', 'A'), b = make('b', 'B'), c = make('c'); throw 'x'; }); run(() => { using a = make('a', 'A'); return 1; }); run(() => { using a = make('a', 'A'); null.x; }); run(() => { using a = make('a'); null.x; }); run(() => { try { throw 'x'; } finally { using a = make('a', 'A'); } }); run(() => { try { throw 'x'; } finally { try { using a = make('a', 'A'); } catch {} } }); run(() => { l: { using a = make('a', 'A'); break l; } }); return log.join();",
                "-c,-b,-a,!(A (B x)),-a,!A,-a,!(A TypeError),-a,!TypeError,-a,!A,-a,!x,-a,!A"
            ),
            // Only what has been declared is disposed of, by the method that the value had then.
            (
                "const log = [], make = (n, e) => ({n, [Symbol.dispose]() { log.push('-' + n); if (e) throw e; }}), show = v => v instanceof SuppressedError ? '(' + show(v.error) + ' ' + show(v.suppressed) + ')' : v.name ?? v, run = f => { try { log.push('=' + f()); } catch (e) { log.push('!' + show(e)); } }; run(() => { for (let i = 0; i < 3; i++) try { if (i) throw i; using a = make('a'); } catch (e) { log.push('c' + e); } }); run(() => { using a = make('a'), b = (() => { throw 'i'; })(), c = make('c'); }); run(() => { using a = make('a'); using b = {}; }); run(() => { using a = 1; }); run(() => { using a = {[Symbol.dispose]: 1}; }); run(() => { const o = make('o'); using a = o; o[Symbol.dispose] = () => log.push('no'); }); run(() => { using a = a; }); run(() => { using a = make('a'); a = 1; }); return log.join();",
                "-a,c1,c2,=undefined,-a,!i,-a,!TypeError,!TypeError,!TypeError,-o,=undefined,!ReferenceError,-a,!TypeError"
            ),
            // A resource of a loop head lives as long as the loop, and one of `for…of` as long as an iteration, before a close.
            (
                "const log = [], make = (n, e) => ({n, [Symbol.dispose]() { log.push('-' + n); if (e) throw e; }}), show = v => v instanceof SuppressedError ? '(' + show(v.error) + ' ' + show(v.suppressed) + ')' : v.name ?? v, run = f => { try { log.push('=' + f()); } catch (e) { log.push('!' + show(e)); } }; const list = (...l) => ({[Symbol.iterator]() { let i = 0; return {next: () => ({value: l[i++], done: i > l.length}), return() { log.push('close'); return {}; }}; }}); run(() => { let n = 0; const f = []; for (using a = make('h'); n < 2; n++) f.push(() => a.n + n); return f.map(g => g()).join(''); }); run(() => { for (using a = make('t'); (() => { throw 'x'; })();); }); run(() => { for (using a of [make('a'), null, make('b')]) { if (!a) continue; log.push(a.n); } }); run(() => { for (using a of list(make('a'), make('b'))) return a.n; }); run(() => { for (using a of list(make('a', 'A'))) throw 'x'; }); run(() => { for (using a of list(1)); }); o: for (const x of list(1, 2)) for (using a of list(make('q'), make('r'))) { if (x === 2) break o; continue o; } return log.join();",
                "-h,=h2h2,-t,!x,a,-a,b,-b,=undefined,-a,close,=a,-a,close,!(A x),close,!TypeError,-q,close,-q,close,close"
            ),
            // The elements of an arguments object stand for the parameters, however either changes.
            (
                "const out = []; out.push((function (a, b) { a = 9; (() => { b = 8; })(); return [...arguments, arguments.length]; })(1, 2, 3), (function (a) { var a = 5; return arguments[0]; })(1), (function (a) { function a() {} return typeof arguments[0]; })(1), (function (a) { for (a in {k: 1}); return arguments[0]; })(1), (function (a, b) { arguments[0]++; [arguments[1]] = [7]; return [a, b]; })(1, 2), (function (a) { (x => { x[0] = 5; })(arguments); return a; })(1), (function (a, f) { arguments[1](); return a; })(1, function () { this[0] = 6; }), (function (a) { (() => { arguments[0] = 3; })(); return a; })(1), (function (a, a) { a = 6; return [arguments[0], arguments[1]]; })(1, 2), (function (a, b) { b = 6; arguments[1] = 7; return [b, arguments.length]; })(1)); return out.join(' ');",
                "9,8,3,3 5 function k 2,7 5 6 3 1,6 6,1"
            ),
            // An element that is deleted or becomes read-only no longer stands for its parameter.
            (
                "const out = []; for (const change of [l => { delete l[0]; }, l => Object.freeze(l), l => Object.defineProperty(l, 0, {writable: false}), l => Object.defineProperty(l, 0, {value: 4}), l => Object.defineProperty(l, 0, {get: () => 'g'})]) out.push((function (a) { a = 2; change(arguments); a = 3; return a + ':' + arguments[0]; })(1)); return out.join();",
                "3:undefined,3:2,3:2,3:3,3:g"
            ),
            // Functions in a parameter list do not see what the body declares, and those of the body do.
            (
                "function f(a, g = () => a, s = v => { a = v; }) { var a; const old = a; a = 5; s(7); return [old, a, g(), (() => a)()]; } var x = 1; function h(g = () => x) { let x = 2; return [x, g()]; } function k(g = () => arguments[1]) { var arguments = 3; return [arguments, g()]; } function m(a = b, b) {} let e; try { m(); } catch (t) { e = t.name; } return [f(1), h(), k(undefined, 4), (function ({a, b: [c = a] = []} = {}, ...r) { return () => [a, c, r]; })({a: 1}, 4, 5)(), e].join();",
                "1,5,7,5,2,1,3,4,1,1,4,5,ReferenceError"
            ),
            // `call` and `apply` without arguments.
            (
                "function target() { return typeof this; } const via = [b => b.call(), b => b.apply()], b = target.bind({}); return [via[0](b), via[1](b), via[0](target), via[1](target), via[0](Math.max), via[1](Math.min)].join();",
                "object,object,object,object,-Infinity,Infinity"
            ),
        ]
    )
    func languageRules(body: String, expected: String) throws {
        let context = JSContext()
        let compiled = try function("function () { \(body) }", in: context)
        // The evaluator of the syntax tree runs a function with a direct eval.
        let evaluated = try function("function () { eval(''); \(body) }", in: context)
        #expect(try context.interpreter.invoke(compiled, this: .undefined, []).description == expected)
        #expect(try context.interpreter.invoke(evaluated, this: .undefined, []).description == expected)
        #expect(code(of: compiled) != nil)
        #expect(code(of: evaluated) == nil)
    }

    @Test(
        "Generators go on where they have stopped in both engines",
        arguments: [
            // What each kind of resumption does before the first statement, at a yield and after the end.
            (
                "function* g() {E const x = yield 1; log(x); return x * 2; } const i = g(); show(i.next('lost')); show(i.next(4)); show(i.next()); show(i.return(5)); fails(() => i.throw(6));",
                "1- 4 8+ undefined+ 5+ !6"
            ),
            (
                "function* g() {E log('no'); } const i = g(), k = g(); show(i.return(1)); show(i.next()); fails(() => k.throw(2)); show(k.next());",
                "1+ undefined+ !2 undefined+"
            ),
            // Nested finally blocks, which can stop the generator themselves.
            (
                "function* g() {E try { try { yield 1; } finally { log('a'); yield 2; } } finally { log('b'); yield 3; } } const i = g(); show(i.next()); show(i.return(9)); show(i.next()); show(i.next()); show(i.next());",
                "1- a 2- b 3- 9+ undefined+"
            ),
            (
                "function* g() {E try { try { yield 1; } finally { log('a'); yield 2; } } catch (e) { log('c' + e); throw e + 1; } finally { log('b'); yield 3; } } const i = g(); show(i.next()); show(i.throw(9)); show(i.next()); fails(() => i.next()); show(i.next());",
                "1- a 2- c9 b 3- !10 undefined+"
            ),
            // An error of the engine is the same object after the block has stopped, also with others between.
            (
                "function* g() {E try { null.x; } finally { yield 1; } } const a = g(), b = g(); show(a.next()); show(b.next()); try { a.next(); } catch (e) { log(e instanceof TypeError); } try { b.return(4); log('kept'); } catch { log('lost'); }",
                "1- 1- true kept"
            ),
            (
                "function* g() {E for (const x of [1, 2]) { try { throw x; } catch (e) { try { yield e; } finally { if (x == 1) continue; } } } } for (const x of g()) log(x);",
                "1 2"
            ),
            (
                "function* g() {E try { yield 1; } finally { return 2; } } const i = g(), k = g(); i.next(); k.next(); show(i.throw(3)); show(k.return(4));",
                "2+ 2+"
            ),
            // Leaving a loop closes its iterator, and a generator that has failed has nothing to close.
            (
                "function* g() {E for (const x of source()) yield x; } const i = g(), k = g(); i.next(); k.next(); show(i.return(3)); fails(() => k.throw(4)); for (const x of g()) break; const [a] = g(); log(a);",
                "closed 3+ closed !4 closed closed 0"
            ),
            (
                "function* g() {E try { yield 1; throw 2; } finally { log('f'); } } fails(() => { for (const x of g()) log(x); }); fails(() => { const [a, b] = g(); }); fails(() => [...g()]); fails(() => new Map(g()));",
                "1 f !2 f !2 f !2 f !TypeError"
            ),
            // A delegate gets every resumption, and its results leave the generator as they are.
            (
                "function* h() { try { log(yield 1); yield 2; } finally { log('h'); } return 3; } function* g() {E log(yield* h()); return yield* h(); } const i = g(); show(i.next()); show(i.next('v')); show(i.next()); show(i.return(7)); show(i.next());",
                "1- v 2- h 3 1- h 7+ undefined+"
            ),
            (
                "function* h() { try { yield 1; } catch (e) { log('h' + e); yield 2; } } function* g() {E yield* h(); yield 3; } const i = g(); i.next(); show(i.throw(8)); show(i.next()); fails(() => i.throw(9)); show(i.next());",
                "h8 2- 3- !9 undefined+"
            ),
            (
                "function* g() {E return yield* source({next(v) { log('n' + v); return {done: false, get value() { log('read'); return 1; }}; }}); } const i = g(); log('value' in i.next(4)); i.next(5); show(i.return(6)); show(i.next());",
                "nundefined true n5 closed undefined+ undefined+"
            ),
            (
                "function* g() {E try { yield* source(); } catch (e) { log(e.name); yield 'c'; } } const i = g(); i.next(); show(i.throw(1)); const k = (function* () {E yield* source({return: null}); })(); k.next(); show(k.return(2));",
                "closed TypeError c- 2+"
            ),
            (
                "function* g(o) {E return yield* source(o); } const i = g({return: v => ({done: false, value: v + 1})}), k = g({throw: v => ({done: true, value: v + 2})}), l = g({return: () => 1}); i.next(); k.next(); l.next(); show(i.return(1)); show(i.next()); show(k.throw(1)); fails(() => l.return(1)); show(l.next());",
                "2- 1- 3+ !TypeError undefined+"
            ),
            (
                "function* w(n) {E if (n > 0) { yield* w(n - 1); yield n; yield* w(n - 1); } } log([...w(3)].join('')); let s = 0; for (const x of w(5)) s += x; log(s);",
                "1213121 57"
            ),
            // `return` and `throw` reach the innermost generator and leave through all of them.
            (
                "function* a(k) {E try { yield 1; } catch (e) { log('c' + e); yield 2; return 3; } finally { log('f'); if (k) yield 4; if (k > 1) throw 5; } } function* b(k) {E try { log(yield* a(k)); } finally { log('g'); } return 6; } const go = (k, ...steps) => { const i = (function* () {E return yield* b(k); })(); i.next(); for (const s of steps) try { show(i[s](7)); } catch (e) { log('!' + e); } }; go(0, 'return', 'next'); go(0, 'throw', 'next', 'next'); go(0, 'throw', 'throw', 'next'); go(1, 'return', 'next', 'next'); go(1, 'return', 'return', 'next'); go(2, 'return', 'next', 'next');",
                "f g 7+ undefined+ c7 2- f 3 g 6+ undefined+ c7 2- f g !7 undefined+ f 4- 7 g 6+ undefined+ f 4- g 7+ undefined+ f 4- g !5 undefined+"
            ),
            // An array needs no iterator until one of the other operations looks for its methods.
            (
                "function* g(x) {E return yield* x; } const l = [1, , 3], i = g(l), k = g([1, 2]), m = g([1, 2]), p = Object.getPrototypeOf([][Symbol.iterator]()); show(i.next()); show(i.next()); l.push(4); show(i.next()); show(i.next()); show(i.next()); k.next(); show(k.return(5)); m.next(); p.throw = function (v) { log('t' + v + (p === Object.getPrototypeOf(this))); return {value: v}; }; show(m.throw(6)); show(m.next()); delete p.throw; fails(() => m.throw(7)); show(m.next());",
                "1- undefined- 3- 4- undefined+ 5+ t6true 6- 2- !TypeError undefined+"
            ),
            // Methods that a script puts in front of the intrinsic ones.
            (
                "function* g() {E yield 1; yield 2; } const all = () => { const l = [...g()]; for (const x of g()) l.push(x); const [a] = g(); log(l.concat(a)); }; const own = g.prototype, base = Object.getPrototypeOf(own), other = () => [7][Symbol.iterator](); all(); own[Symbol.iterator] = other; all(); delete own[Symbol.iterator]; all(); base[Symbol.iterator] = other; all(); delete base[Symbol.iterator]; all(); own.next = () => ({done: true}); all(); delete own.next; const next = base.next; base.next = function () { const r = next.call(this); return {done: r.done, value: r.value * 10}; }; all(); base.next = next; const i = g(); i.next = () => ({done: true}); log([...i].length); all();",
                "1,2,1,2,1 7,7,7 1,2,1,2,1 7,7,7 1,2,1,2,1  10,20,10,20,10 0 1,2,1,2,1"
            ),
            // A `return` closes the iterations of patterns that it leaves, the inner ones first.
            (
                "const own = (name, value) => source({next: () => ({done: false, value}), return() { log(name); return name == 'bad' ? 1 : {done: true}; }}); function* g() {E const [a, [b = yield 1]] = own('outer', own('inner')); } const i = g(); i.next(); log('m'); show(i.return(2)); const k = (function* () {E [{}[yield 3]] = own('bad'); })(); k.next(); fails(() => k.return(4));",
                "m inner outer 2+ bad !TypeError"
            ),
            // A generator cannot resume itself.
            (
                "let i; function* g() {E fails(() => i.next()); fails(() => { for (const x of i); }); fails(() => i.return()); fails(() => { const [a] = i; }); yield 1; } i = g(); show(i.next()); show(i.next());",
                "!TypeError !TypeError !TypeError !TypeError 1- undefined+"
            ),
            // Values and names that are in use at a yield.
            (
                "function* g(a, b = a + 1, ...r) {E a += yield [a, b, r]; const o = {a, [yield a]: yield b}; return Math.max(yield o, ...(yield 0)) + `${yield 1}`; } const i = g(1, undefined, 3); log(JSON.stringify(i.next().value)); show(i.next(4)); show(i.next('k')); log(JSON.stringify(i.next(6).value)); i.next(7); i.next([8, 9]); show(i.next('!'));",
                "[1,2,[3]] 5- 2- {\"a\":5,\"k\":6} 9!+"
            ),
            (
                "function* g() {E const f = []; for (let i = 0; i < 3; i++) { f.push(() => i); yield i; { let i = 'in'; f.push(() => i); yield; } } return f.map(f => f()).join(); } let r; const i = g(); while (!(r = i.next()).done); log(r.value);",
                "0,in,1,in,2,in"
            ),
            (
                "function* g() {E class A { static [yield 1] = 2; [yield 3]() { return 4; } } undeclaredByTheTest = 1; delete globalThis.undeclaredByTheTest; return A.x + new A().y(); } const i = g(), k = g(); i.next(); i.next('x'); show(i.next('y')); k.next(); show(k.return(5));",
                "6+ 5+"
            ),
            // Parameters run at the call, the statements at the first resumption.
            (
                "function* g(a = log('p')) {E log('s'); yield; } const i = g(); log('m'); i.next(); fails(() => (function* (a = (() => { throw 1; })()) {E})());",
                "p m s !1"
            ),
            (
                "function* g() {E } function* k() {E } k.prototype = 1; log(g() instanceof g); log(Object.getPrototypeOf(k()) === Object.getPrototypeOf(g.prototype)); fails(() => new g()); fails(() => g().next.call({})); const n = g().next; function* two() {E yield 1; yield 2; } const i = two(); show(n.call(i)); show(Reflect.apply(n, i, [])); show(n.apply(i));",
                "true true !TypeError !TypeError 1- 2- undefined+"
            ),
            (
                """
                const proto = Object.getPrototypeOf(function* () {E});
                const Make = proto.constructor;
                log(Make.name);
                log(Object.getPrototypeOf(Make) === Function && Make.prototype === proto);
                class Derived extends Make {}
                const f = new Derived('x', 'yield x; return x + 1');
                log(f instanceof Derived && f instanceof Make);
                const iter = f(5);
                show(iter.next());
                show(iter.next());
                show(Make('yield 9')().next());
                fails(() => new f());
                fails(() => Make('yield', ''));
                """,
                "GeneratorFunction true true 5- 6+ 9- !TypeError !SyntaxError"
            ),
        ]
    )
    func generatorRules(body: String, expected: String) throws {
        #expect(try log(of: body, expected))
    }

    @Test(
        "Async functions go on where they have stopped in both engines",
        arguments: [
            // The code up to the first await runs at the call, and errors reject the promise.
            (
                "async function f(a) {E log('in'); if (a) throw a; } const p = f(); log('out'); f(1).catch(e => log('c' + e)); (async function (a = null.x) {E })().catch(e => log(e.name)); log(p instanceof Promise); p.then(log);",
                "in out in true c1 TypeError undefined"
            ),
            // Each kind of value takes its own number of jobs.
            (
                "(async function () {E for (let i = 0; i < 6; i++) { await 0; log(i); } })(); const go = (n, f) => { (async function () {E try { await f(); } catch {} log(n); })(); }; go('v', () => 1); go('p', () => Promise.resolve(1)); go('r', () => Promise.reject(1)); go('t', () => ({then(r) { log('then'); r(); }})); go('a', async function () {E return 1; }); go('q', async function () {E return Promise.resolve(1); }); go('w', async function () {E return await 1; }); Promise.resolve().then(() => log('x')).then(() => log('y')).then(() => log('z'));",
                "0 v p r then a x 1 t w y 2 q z 3 4 5"
            ),
            (
                "let go; const wait = new Promise(r => go = r); const f = async function (n) {E log(n + await wait); }; f('a'); wait.then(() => log('b')); f('c'); go(1); f('d');",
                "a1 b c1 d1"
            ),
            // Blocks that stop again on the way out.
            (
                "const f = async function (v) {E try { try { await 0; if (v) throw v; return 'r'; } finally { await 1; log('a'); } } catch (e) { log(e); return await 'c'; } finally { await 2; log('b'); } }; f().then(log); f('t').then(log);",
                "a a t b r b c"
            ),
            (
                "(async function () {E for (const x of [1, 2, 3]) { try { await x; if (x == 1) continue; break; } finally { await 0; log(x); } } })(); (async function () {E try { await null.x; } finally { await 0; log('f'); } })().catch(e => log(e.name)); (async function () {E try { throw 1; } finally { await 0; return 2; } })().then(log);",
                "f 1 TypeError 2 2"
            ),
            (
                "(async function () {E for (const x of source()) { await 0; if (x) throw 'e'; } })().catch(log); (async function () {E for (const x of source()) return await x; })().then(log);",
                "closed closed 0 e"
            ),
            // What is in use at an await.
            (
                "(async function (a, ...r) {E a += await (a = 5); const o = {a, [await 'k']: await r}; log(JSON.stringify([o, ...await r, await this, arguments.length]) + `${await 1}${await 2}`); const f = []; for (let i = 0; i < 2; i++) { f.push(() => i); await 0; } log(f.map(f => f())); class A { static [await 's'] = 1; } log(A.s); }).call(true, 1, 2, 3);",
                "[{\"a\":6,\"k\":[2,3]},2,3,true,3]12 0,1 1"
            ),
            // The results of a promise that resolves with itself, of a getter that throws and of a subclass.
            (
                "let p; p = (async function () {E await 0; return p; })(); p.catch(e => log(e.name)); (async function () {E try { await {get then() { throw 'g'; }}; } catch (e) { log(e); } class P extends Promise {} log(await P.resolve('s')); return {then: 1}; })().then(v => log(v.then));",
                "g TypeError s 1"
            ),
        ]
    )
    func asyncRules(body: String, expected: String) throws {
        #expect(try log(of: body, expected))
    }

    @Test(
        "Async generators and loops go on where they have stopped in both engines",
        arguments: [
            // What waits in the queue, and what each request does before the first statement, at a yield and after the
            // end.
            (
                "async function* g() {E const x = yield 1; log(x); try { yield x * 2; } finally { log('f'); } } const i = g(), all = [i.next('lost'), i.next(4), i.return(5), i.next(), i.return(6), i.throw(7)]; log('out'); for (const p of all) p.then(show, e => log('!' + e)); const k = g(); k.return(1).then(show); k.next().then(show); const l = g(); l.throw(2).catch(log); l.next().then(show);",
                "out 4 2 undefined+ 1- 1+ undefined+ 8- f 5+ undefined+ 6+ !7"
            ),
            // Each kind of value takes its own number of jobs at a yield and at a return.
            (
                "const ticks = async function (n) {E for (let i = 0; i < n; i++) { await 0; log(i); } }; ticks(9); const go = (n, f) => { const i = f(); i.next().then(r => { log(n + r.value); return i.next(); }).then(r => log(n + r.value)); }; go('a', async function* () {E yield 1; return 2; }); go('b', async function* () {E yield Promise.resolve(3); return Promise.resolve(4); }); go('c', async function* () {E yield {then(r) { r(5); }}; });",
                "0 1 a1 b3 2 c5 3 4 a2 b4 5 cundefined 6 7 8"
            ),
            // A rejected promise is an error at its yield, and ends the generator at a return.
            (
                "async function* g() {E try { yield Promise.reject(1); } catch (e) { log('c' + e); yield 2; } return Promise.reject(3); } const i = g(); i.next().then(show); i.next().then(show, e => log('!' + e)); i.next().then(show);",
                "c1 2- !3 undefined+"
            ),
            // `return` waits for its value: a rejected one is an error at the yield, and otherwise rejects the request.
            (
                "const bad = () => { const p = Promise.reject('r'); p.catch(() => {}); return p; }; (async () => { const g = async function* () {E try { yield 1; } catch (e) { log('c' + e); yield 2; } finally { log('f'); } }; let i = g(); await i.next(); show(await i.return(bad())); show(await i.next()); show(await i.next()); i = g(); await i.return(bad()).catch(e => log('!' + e)); show(await i.next()); await i.return(bad()).catch(e => log('!' + e)); show(await i.return(Promise.resolve(3))); i = g(); await i.next(); show(await i.return(Promise.resolve(4))); i = (async function* () {E try { yield 1; } finally { log('x'); await 0; log('y'); } })(); await i.next(); await i.return(bad()).catch(e => log('!' + e)); show(await i.next()); })();",
                "cr 2- f undefined+ undefined+ !r undefined+ !r 3+ f 4+ x y !r undefined+"
            ),
            // A delegate gets every request and has the last word on it.
            (
                "const wrap = o => ({[Symbol.asyncIterator]() { return this; }, next(v) { log('n' + v); return {done: false, value: 'v'}; }, ...o}); (async () => { const g = async function* (o) {E try { log(yield* wrap(o)); } finally { log('f'); } return 'end'; }; let i = g({}); show(await i.next(1)); show(await i.next(2)); show(await i.return(3)); i = g({return: v => { log('r' + v); return {done: v == 5, value: v + 'x'}; }}); await i.next(); show(await i.return(4)); show(await i.return(5)); show(await i.next()); i = g({throw: v => ({done: true, value: v + 't'})}); await i.next(); show(await i.throw(6)); i = g({return: () => { log('closed'); return {}; }}); await i.next(); await i.throw(7).catch(e => log(e.name)); i = g({return: () => 1}); await i.next(); await i.return(8).catch(e => log(e.name)); show(await i.next()); })();",
                "nundefined v- n2 v- f 3+ nundefined r4 4x- r5 f 5x+ undefined+ nundefined 6t f end+ nundefined closed f TypeError nundefined f TypeError undefined+"
            ),
            // Delegates of each kind.
            (
                "async function* a() {E try { log(yield 1); yield 2; } finally { log('a'); await 0; } return 3; } async function* b() {E log(yield* a()); yield* [4, Promise.resolve(5)]; return yield* (function* () { yield 6; return 7; })(); } (async () => { const i = b(); show(await i.next()); show(await i.next('v')); for (let r; !(r = await i.next()).done || show(r);) show(r); const k = b(); await k.next(); show(await k.return(8)); show(await k.next()); const l = b(); await l.next(); await l.throw(9).catch(log); })();",
                "1- v 2- a 3 4- 5- 6- 7+ a 8+ undefined+ a 9"
            ),
            // Loops over each kind of source.
            (
                "(async function () {E for await (const x of [1, Promise.resolve(2), {then(r) { r(3); }}]) log(x); for await (const {a = 'd', ...r} of (async function* () {E yield {b: 1}; yield {a: 2}; })()) log(a + JSON.stringify(r)); let y; for await (y of new Set([4])); log(y); const f = []; for await (let z of [5, 6]) f.push(() => z++); log(f.map(f => f() + f()).join()); label: for await (const x of [1, 2]) for await (const y of [3, 4]) { if (y == 4) continue label; log(x + y); if (x == 2) break label; } try { for await (const x of 5); } catch (e) { log(e.name); } })();",
                "1 2 3 d{\"b\":1} 2{} 4 11,13 4 5 TypeError"
            ),
            // Leaving a loop closes its source and waits for that, and its errors have their usual rank.
            (
                "const it = (o = {}) => ({n: 0, [Symbol.asyncIterator]() { return this; }, next() { return {done: false, value: this.n++}; }, return() { log('closed'); return {then(r) { log('waited'); r({}); }}; }, ...o}); (async function () {E for await (const x of it()) if (x) break; try { for await (const x of it()) throw 't'; } catch (e) { log(e); } try { for await (const x of it({return: () => 1})) break; } catch (e) { log(e.name); } try { for await (const x of it({return: () => { throw 'r'; }})) throw 'b'; } catch (e) { log(e); } try { for await (const x of it({return: () => Promise.reject('p')})) break; } catch (e) { log(e); } for await (const x of it({return: null})) break; try { for await (const x of it({next: () => 1})); } catch (e) { log(e.name); } try { for await (const x of it({next: () => { throw 'n'; }})); } catch (e) { log(e); } try { for await (const {a: {b}} of it()); } catch (e) { log(e.name); } return await (async function () {E for await (const x of it()) try { return 'ret'; } finally { log('f'); } })(); })().then(log);",
                "closed waited closed waited t TypeError b p TypeError n closed waited TypeError f closed waited ret"
            ),
            // A promise from a synchronous source that rejects closes the source.
            (
                "(async function () {E try { for await (const x of source({next: () => ({done: false, value: Promise.reject('v')})})); } catch (e) { log(e); } for await (const x of source()) { if (x) break; await 0; } })().then(log);",
                "closed v closed undefined"
            ),
            // Blocks that stop again on the way out, also while an error waits.
            (
                "async function* g() {E try { try { yield 1; null.x; } finally { yield 2; log(await 'a'); } } catch (e) { log(e.name); throw 'z'; } finally { yield 3; } } (async () => { try { for await (const x of g()) log(x); } catch (e) { log(e); } const i = g(); await i.next(); show(await i.return('r')); show(await i.next()); show(await i.next()); show(await i.next()); })();",
                "1 2 a TypeError 3 z 2- a 3- r+ undefined+"
            ),
            // Parameters run at the call.
            (
                "async function* g(a = log('p'), ...r) {E log('s'); yield [this.k, a, r, arguments.length].join(); } const i = g.call({k: 1}, undefined, 2); log('m'); i.next().then(show); try { (async function* (a = null.x) {E })(); } catch (e) { log(e.name); } const p = g.prototype; log(i instanceof g); log(Object.getPrototypeOf(p) === Object.getPrototypeOf((async function* () {}).prototype)); fails(() => new g()); i.next.call({}).catch(e => log(e.name));",
                "p m s TypeError true true !TypeError TypeError 1,,2,2-"
            ),
            // Requests that the generator makes itself, also while it ends.
            (
                "let i; const g = async function* () {E i.next('a').then(show); i.return('b').then(show); log(yield 1); try { i.next().then(show); yield 2; } finally { i.next().then(show); log('f'); } }; i = g(); i.next().then(show); (async () => { let k; const h = async function* () {E k.next().then(show); try { return {then(r) { k.next().then(show); log('t'); r('v'); }}; } finally { log('h'); } }; k = h(); show(await k.next()); show(await k.next()); })();",
                "a t 1- h 2- f v+ undefined+ undefined+ b+ undefined+ undefined+ undefined+"
            ),
            // Disposal waits for each resource, in blocks and in loops.
            (
                "const s = (n, e) => ({[Symbol.dispose]() { log(n); if (e) throw e; }}), a = (n, e) => ({async [Symbol.asyncDispose]() { log(n); await 0; log(n + n); if (e) throw e; }}); const run = async f => { try { log(await f()); } catch (e) { const t = e => e instanceof SuppressedError ? `(${t(e.error)},${t(e.suppressed)})` : e.name ?? e; log(t(e)); } }; (async () => { await run(async () => {E await using x = a('x'), y = s('y'); using z = s('z'); log('b'); return 'r'; }); await run(async () => {E await using x = a('x', 1), y = s('y', 2); throw 3; }); await run(async () => {E await using x = {}; }); await run(async () => {E await using x = null, y = undefined; return x + '' + y; }); await run(async () => {E for (const n of ['p', 'q', 'r']) { await using x = a(n); if (n == 'p') continue; log('l'); break; } return 'e'; }); await run(async () => {E for (await using x of [a('u'), s('v')]) log('i'); for await (await using x of [a('w')]) return 'j'; }); })();",
                "b z y x xx r y x xx (1,(2,3)) TypeError nullundefined p pp l q qq e i u uu i v w ww j"
            ),
            // A block waits once for resources that have nothing to wait for.
            (
                "const f = async (n, f) => {E await f(); log(n); }; f('0', async () => {E { await using a = null; } }); f('1', async () => {E { await using a = {[Symbol.dispose]() { return new Promise(() => {}); }}; } }); f('2', async () => {E { using a = {[Symbol.dispose]() {}}; await using b = null; } }); f('3', async () => {E { await using a = null, b = {async [Symbol.asyncDispose]() {}}; } }); f('n', async () => {E }); Promise.resolve().then(() => log('a')).then(() => log('b')).then(() => log('c')).then(() => log('d')).then(() => log('e'));",
                "n a 0 1 2 3 b c d e"
            ),
            // Disposal in a generator, on each way out.
            (
                "const a = n => ({async [Symbol.asyncDispose]() { log(n); await 0; log(n + n); }}); const g = async function* () {E await using x = a('x'); yield 1; for (const n of [1, 2]) { await using y = a('y'); yield n; } }; (async () => { for await (const v of g()) log(v); const i = g(); await i.next(); show(await i.return('r')); const k = g(); await k.next(); await k.throw('t').catch(log); })();",
                "1 1 y yy 2 y yy x xx x xx r+ x xx t"
            ),
        ]
    )
    func asyncIterationRules(body: String, expected: String) throws {
        #expect(try log(of: body, expected))
    }

    @Test("A function of a block becomes the value of its variable where it is declared")
    func functionsOfBlocks() throws {
        let context = JSContext()
        try context.evaluate(
            """
            var log = [];
            (() => { var f = 1; { log.push(typeof f, (() => f)().name); inner(); f = 2; function f() {} } log.push(f); function inner() { log.push(f); } })();
            [...(function* () { { yield; function g() {} } log.push(typeof g); })()];
            (async () => { switch (await 1) { case await 1: function h() {} } log.push(typeof h); })();
            """
        )
        try context.performMicrotaskCheckpoint()
        #expect(try context.evaluate("log.join()").description == "function,f,1,2,function,function")
    }

    @Test("An error that a script cannot observe ends a generator and an async function without their blocks")
    func hiddenErrorsEndCoroutines() throws {
        let context = JSContext(limits: .init(maximumSteps: 10_000))
        try context.evaluate(
            """
            var log = [];
            function* spin() { try { yield 1; for (;;); } finally { log.push('finally'); } }
            async function turn() { try { await 1; for (;;); } finally { log.push('finally'); } }
            var stream = spin(); stream.next();
            """
        )
        #expect(throws: JSError.budgetExceeded("maximumSteps reached")) {
            try context.evaluate("for (const item of stream);")
        }
        #expect(try context.evaluate("stream.next().done + ' ' + log.length").description == "true 0")
        try context.evaluate("turn().then(() => log.push('then'), () => log.push('catch'));")
        let checkpoint = try context.performMicrotaskCheckpoint()
        #expect(checkpoint.uncaughtErrors == [.budgetExceeded("maximumSteps reached")])
        #expect(try context.evaluate("log.length").description == "0")
    }

    /// Notes what happens in `lines`.
    private static let helpers = """
        const lines = [], log = v => { lines.push(String(v)); };
        const show = r => log(r.value + (r.done ? '+' : '-'));
        const fails = f => { try { f(); log('no error'); } catch (e) { log('!' + (e?.name ?? e)); } };
        const source = o => ({
            n: 0, [Symbol.iterator]() { return this; }, next() { return {done: false, value: this.n++}; },
            return() { log('closed'); return {done: true}; }, ...o,
        });
        """

    /// Runs statements twice: with the functions as bytecode, and with a direct eval in place of each `E`,
    /// which leaves the function to the evaluator of the syntax tree.
    private func log(of body: String, _ expected: String) throws -> Bool {
        return try ["", "eval('');"].allSatisfy { statement in
            let context = JSContext()
            let code = body.replacingOccurrences(of: "{E", with: "{" + statement)
            try context.evaluate("\(Self.helpers) (() => { \(code) })()")
            try context.performMicrotaskCheckpoint()
            let found = try context.evaluate("lines.join(' ')").description
            if found != expected { Issue.record("found \(found)") }
            return found == expected
        }
    }

    @Test(
        "The value of a script and of an indirect eval is that of the last statement with one",
        arguments: [
            ("", "undefined"),
            ("var a = 1;", "undefined"),
            ("1; var a = 2;", "1"),
            ("1; let b = 2;", "1"),
            ("1; ;", "1"),
            ("1; {}", "1"),
            ("1; function f() {}", "1"),
            ("1; class C {}", "1"),
            ("{ 1; { 2; } var a; }", "2"),
            // Statements whose value is undefined until a statement in them has one.
            ("1; if (false) 2;", "undefined"),
            ("1; if (true) {}", "undefined"),
            ("1; if (true) 2; else 3;", "2"),
            ("1; if (0) 2; else {}", "undefined"),
            ("1; while (false) 2;", "undefined"),
            ("1; do { 2; } while (false);", "2"),
            ("1; for (let i = 0; i < 3; i++) i;", "2"),
            ("1; for (let i = 0; i < 3; i++) {}", "undefined"),
            ("1; for (2; false; 3) 4;", "undefined"), ("1; for (const x of []) x;", "undefined"),
            ("1; for (const x of [4, 5]) x;", "5"),
            ("1; for (const x in {k: 1}) x;", "k"),
            ("1; switch (1) { }", "undefined"),
            ("1; switch (1) { case 1: 2; case 2: 3; }", "3"),
            ("1; switch (1) { case 1: 2; break; case 2: 3; }", "2"),
            ("1; switch (1) { case 1: { 2; } default: var a; }", "2"),
            // A jump keeps the value of the statement before it.
            ("1; do { 2; break; 3; } while (true);", "2"),
            ("1; do { break; } while (true);", "undefined"),
            ("for (let i = 0; i < 3; i++) { i; if (i == 1) continue; if (i == 2) break; }", "undefined"),
            ("for (let i = 0; i < 3; i++) { i; if (i == 1) break; }", "undefined"),
            ("1; L: { 2; break L; }", "2"),
            ("1; L: { break L; }", "1"),
            ("L: for (const x of [1, 2]) { x; for (;;) { x * 10; continue L; } }", "20"),
            ("1; L: { 2; { break L; } 3; }", "2"),
            ("1; L: ;", "1"),
            // A finally block gives its value only if a jump leaves it.
            ("1; try { 2; } finally { 3; }", "2"),
            ("1; try { } finally { 3; }", "undefined"),
            ("1; try { throw 2; } catch (e) { }", "undefined"),
            ("1; try { 2; throw 3; } catch (e) { e; }", "3"),
            ("1; try { 2; throw 3; } catch { var a; } finally { 4; }", "undefined"),
            ("do { 2; try { 3; } finally { 4; break; } } while (false);", "4"),
            ("do { 2; try { 3; } finally { break; } } while (false);", "undefined"),
            ("do { 2; try { 3; break; } finally { 4; } } while (false);", "3"),
            ("L: { try { 1; } finally { try { 2; break L; } finally { 3; } } }", "2"),
            ("1; try { do { 2; break; } while (0); } finally { 5; }", "2"),
            // Expressions.
            ("var f = () => 1; f(), 2;", "2"),
            ("let o = {n: 1}; o.n++;", "1"),
            ("let o = {n: 1}; ++o.n; o.n = 5;", "5"),
            ("var x = 3; x += 1;", "4"),
            ("'use strict'; (() => this === globalThis)();", "true"),
            ("`t${1}`;", "t1"),
            ("null;", "null"),
        ]
    )
    func completionValues(source: String, expected: String) throws {
        // The evaluator of the syntax tree runs code with a direct eval.
        for source in [source, "eval(''); " + source] {
            #expect(try JSContext().evaluate(source).description == expected)
            let context = JSContext()
            context.setGlobal("source", value: .string(source))
            #expect(try context.evaluate("(0, eval)(source)").description == expected)
        }
    }

    @Test(
        "Which code outside of functions the evaluator of the syntax tree runs",
        arguments: [
            ("var a = 1; let b = a; class C {} for (const c of [b]) { () => c; } 'use strict';", nil),
            ("{ using a = null; } label: { break label; } function f() { return eval('1'); }", nil),
            ("await 1; for await (const a of []); await using b = null; export default 1;", nil),
            ("import a from 'a'; import.meta; export { a }; export default class {}", nil),
            ("eval('1');", .directEval), ("() => eval('1');", .directEval), ("with ({}) a;", nil),
        ] as [(String, JSEvaluatorReason?)]
    )
    func programForms(source: String, reason: JSEvaluatorReason?) throws {
        let context = JSContext()
        let module = try? context.parseModule(source, sourceName: "module", importMeta: JSObject())
        let program = try module?.program ?? context.interpreter.parse(source)
        let node = program.function(
            JSProgramCode(keepsValue: true, lexicals: program.declarations.lexicals)
        )
        var found: JSEvaluatorReason?
        do {
            _ = try JSBytecodeCompiler.compile(
                node,
                stackLimit: context.interpreter.executionState.pointee.stackLimit
            )
        } catch JSBytecodeCompiler.Failure.unsupported(let reason) { found = reason }
        #expect(found == reason)
    }

    @Test(
        "Code outside of functions declares and uses its names like the language says",
        arguments: [
            (
                "log(typeof f + typeof v + f()); function f() { return typeof v; } var v = 1; log(f()); const d = Object.getOwnPropertyDescriptor(globalThis, 'v'); log(d.configurable + d.value); log('d' in globalThis);",
                "functionundefinedundefined number 1 false"
            ),
            (
                "fails(() => late); fails(() => { late = 1; }); try { late; } catch (e) { log(e.name); } let late = 2; const get = () => late; late++; log(get()); const k = 1; fails(() => { k = 2; });",
                "!ReferenceError !ReferenceError ReferenceError 3 !TypeError"
            ),
            (
                "log(typeof b); { log(b()); function b() { return 1; } b = 2; } log(b()); switch (0) { default: function s() {} } log(typeof s);",
                "undefined 1 1 function"
            ),
            (
                "class C { static s = C.name; static get() { return C; } } const D = C; C = null; log(D.s + (D.get() === D) + C); const E = class { static n = this.name; }; log(E.n);",
                "Ctruenull E"
            ),
            (
                "const fs = []; for (let i = 0; i < 3; i++) { fs.push(() => i); } for (const [a, b = a] of [[1], [2, 3]]) fs.push(() => a + b); log(fs.map(f => f()));",
                "0,1,2,2,5"
            ),
            (
                "Object.defineProperty(globalThis, 'a', {get() { return 'got'; }, set(v) { log('set' + v); }, configurable: true}); a = 1; log(a); a += 2; Object.defineProperty(globalThis, 'r', {value: 1}); r = 2; log(r);",
                "set1 got setgot2 1"
            ),
            (
                "log(typeof none); try { none; } catch (e) { log(e.name); } none = 1; log(delete none); log(typeof none); log(this === globalThis); log((() => this === globalThis)()); log(typeof arguments);",
                "undefined ReferenceError true undefined true true undefined"
            ),
            (
                "{ using a = {[Symbol.dispose]() { log('a'); }}; log('in'); } log('out');",
                "in a out"
            ),
            (
                "outer: for (const o of source({})) { try { for (const i of source({})) { if (o) break outer; continue outer; } } finally { log('f' + o); } }",
                "closed f0 closed f1 closed"
            ),
        ]
    )
    func scriptRules(source: String, expected: String) throws {
        for source in [source, "eval(''); " + source] {
            let context = JSContext()
            try context.evaluate(Self.helpers)
            try context.evaluate(source)
            #expect(try context.evaluate("lines.join(' ')").description == expected)
        }
    }

    @Test("An indirect eval declares variables of the global object and keeps its other names")
    func indirectEvals() throws {
        let context = JSContext()
        try context.evaluate(Self.helpers)
        try context.evaluate(
            """
            var run = eval, taken = 1; let own = 1;
            log(run('var v = 1; let l = 2; function f() { return l; } { function g() { return v; } } f() + g()'));
            log([typeof v, typeof l, typeof f, typeof g, f() + g()]);
            log(Object.getOwnPropertyDescriptor(globalThis, 'v').configurable && delete f && typeof f);
            log(run('"use strict"; var sv = 3; function sf() { return sv; } sf()') + typeof sv + typeof sf);
            for (const s of ['var own', 'function own() {}', '{ var own; }', 'function NaN() {}', 'break', 'await 1']) fails(() => run(s));
            log(run('let own = 5; let taken = 6; own + taken') + own + taken);
            log(run('this') === globalThis && run("'use strict'; this") === globalThis);
            log(run('run("run(\\'1 + 1\\') + 1") + 1'));
            log(run('try { throw 1; } catch (c) { var c = 2; } c'));
            fails(() => run('throw new RangeError()'));
            log(run('n = 0; for (var i = 0; i < 3; i++) n += i; () => n')());
            """
        )
        #expect(
            try context.evaluate("lines.join(' ')").description == """
                3 number,undefined,function,function,3 undefined 3undefinedundefined !SyntaxError !SyntaxError \
                !SyntaxError !TypeError !SyntaxError !SyntaxError 13 true 4 undefined !RangeError 3
                """
        )
    }

    @Test(
        "Modules declare their names, see imports change and wait at the top level",
        arguments: [
            (
                "import d, { n, add, o as p, later } from 'dep'; import * as all from 'dep'; log(n + add() + n + all.n); log(p === all.o); log(d()); log(later()); fails(() => { n = 5; }); fails(() => n++); fails(() => { [n] = [1]; }); fails(() => { all.n = 1; }); log(typeof n + typeof this);",
                "3 true def l !TypeError !TypeError !TypeError !TypeError numberundefined"
            ),
            (
                "log(typeof f); fails(() => l); try { l; } catch (e) { log(e.name); } var v = 1; let l = 2; function f() { return v + l; } l++; log(f()); log(typeof globalThis.v); { function b() {} } log(typeof b); try { none = 1; } catch (e) { log(e.name); }",
                "function !ReferenceError ReferenceError 4 undefined undefined ReferenceError"
            ),
            (
                "import { n, add } from 'dep'; log(await n); const x = [await 1, ...await [2], `${await 3}`]; add(); log(x.join() + n); for (let i = 0; i < 2; i++) { const f = () => i; await 0; log(f()); } try { await Promise.reject('r'); } catch (e) { log(e); } finally { await 0; log('f'); } class C { [await 'k'] = 1; } log(new C().k);",
                "0 1,2,31 0 1 r f 1"
            ),
            (
                "for await (const x of [1, Promise.resolve(2)]) log(x); await using r = {async [Symbol.asyncDispose]() { await 0; log('r'); }}; L: { await 0; break L; } switch (await 1) { case 1: log('c'); } Promise.resolve().then(() => log('j')); await 0; log('e');",
                "1 2 c j e r"
            ),
            (
                "import { early as soon, first as again, n, add } from 'entry'; export { early }; export let first = 1; export { n, add } from 'dep'; const read = () => { try { return soon; } catch (e) { return e.name; } }; const sum = () => n + again; log(read() + read()); let early = 'set'; log(read()); early = 'changed'; log(read()); for (let i = 0; i < 3; i++) { add(); first++; log(sum()); }",
                "ReferenceErrorReferenceError set changed 3 5 7"
            ),
            (
                "export default (class { static n = this.name; }); import self from 'entry'; log(self.n + self.name); export { l as 'a b' }; import { 'a b' as q } from 'entry'; let l = 1; log(q); l = 2; log(q);",
                "defaultdefault 1 2"
            ),
        ]
    )
    func moduleRules(source: String, expected: String) throws {
        for source in [source, "eval(''); " + source] {
            let context = JSContext()
            try context.evaluate(Self.helpers)
            let sources = [
                "entry": source,
                "dep":
                    "export let n = 0; export const o = {}; export const add = () => ++n; export { later }; let l = 'l'; function later() { return l; } export default () => 'def';",
            ]
            let records = try sources.mapValues {
                try context.parseModule($0, sourceName: "module", importMeta: JSObject())
            }
            let graph = try context.makeModuleGraph(records: records) { $1 }
            try graph.evaluateScript("entry")
            #expect(try context.performMicrotaskCheckpoint().uncaughtErrors.isEmpty)
            #expect(try context.evaluate("lines.join(' ')").description == expected)
        }
    }

    @Test("Errors that leave code outside of functions keep nothing of it")
    func failingPrograms() throws {
        let context = JSContext()
        for source in [
            "for (const a of [1, 2]) { try { [a, {}].map(() => { throw 1; }); } finally { a; } }", "null.x;",
            "(0, eval)('for (const x of [[]]) x.y.z;')", "{ using a = {[Symbol.dispose]() { throw 1; }}; }",
        ] {
            #expect(throws: (any Error).self) { try context.evaluate(source) }
            #expect(context.interpreter.executionState.pointee.frame == nil)
            #expect(context.interpreter.executionState.pointee.callDepth == 0)
            #expect(context.interpreter.pendingErrors.isEmpty)
        }
        let limited = JSContext(limits: .init(maximumSteps: 2000))
        for source in ["for (;;);", "(0, eval)('try { for (;;); } finally { ran = 1; }')"] {
            #expect(throws: JSError.budgetExceeded("maximumSteps reached")) { try limited.evaluate(source) }
            #expect(limited.interpreter.executionState.pointee.frame == nil)
        }
        #expect(try limited.evaluate("typeof ran").description == "undefined")
        weak var tracked: JSObject?
        do {
            let object = JSObject(prototype: nil)
            tracked = object
            context.setGlobal("payload", value: .object(object))
        }
        #expect(throws: (any Error).self) {
            try context.evaluate("{ const held = [payload]; delete globalThis.payload; [held, null.x]; }")
        }
        context.collectCycles()
        #expect(tracked == nil)
    }

    @Test("Long chains of members, calls and assignments compile without nesting")
    func longChains() throws {
        let context = JSContext()
        try context.evaluate(
            "var o = {n: 0, a() { this.n++; return this; }}; o.self = o; var same = () => same;"
        )
        func links(_ count: Int, _ link: (Int) -> String) -> String { (0..<count).map(link).joined() }
        let members = "function f(o) { return o\(links(4000) { _ in ".self" }).n; } f(o)"
        #expect(try context.evaluate(members).description == "0")
        let calls = "function g(o) { return o\(links(2000) { $0 % 2 == 0 ? ".a()" : "?.a()" }).n; } g(o)"
        #expect(try context.evaluate(calls).description == "2000")
        let curried = "function h(f) { return f\(links(2000) { _ in "()" }) === f; } h(same)"
        #expect(try context.evaluate(curried).description == "true")
        let assigned =
            "function k(o) { \(links(60) { "o.p\($0) = o[\($0)] = " }) 7; return Object.keys(o).length; } k({})"
        #expect(try context.evaluate(assigned).description == "120")
    }

    @Test("Finally blocks that jumps leave again and again keep one error each")
    func errorsOfLeftBlocks() throws {
        let context = JSContext()
        let pending = context.interpreter.makeBuiltin("pending", 0) { interpreter, _, _, _ in
            .number(Double(interpreter.pendingErrors.count))
        }
        let deny = context.interpreter.makeBuiltin("deny", 0) { _, _, _, _ in
            throw JSHostException("SecurityError", "Access denied")
        }
        context.setGlobal("pending", value: .object(pending))
        context.setGlobal("deny", value: .object(deny))
        let counts = try context.evaluate(
            """
            function nested(n) {
                for (let i = 0; i < n; i++) { try { null.a; } finally { try { null.b; } finally { continue; } } }
                return pending();
            }
            function beside(n) {
                for (let i = 0; i < n; i++) { l: { try { null.a; } finally { break l; } } try { throw i; } finally { continue; } }
                return pending();
            }
            function around(f) {
                for (let i = 0; i < 2; i++) {
                    try { if (i) f(); } finally { for (let j = 0; j < 3; j++) { try { null.a; } finally { continue; } } }
                }
            }
            [nested(1), nested(50) - nested(1), beside(50) - beside(1)].join()
            """
        )
        #expect(counts.description == "2,0,0")
        // A block inside the one that waits for its end leaves the error of that one alone.
        #expect(throws: JSHostException.self) { try context.evaluate("around(deny)") }
        #expect(context.interpreter.pendingErrors.isEmpty)
    }

    @Test("An error keeps its frames when an iterator of a script is closed on its way out")
    func traceBehindClose() throws {
        let context = JSContext()
        context.enableSourceTracking()
        try context.evaluate(
            """
            const it = {[Symbol.iterator]() { return {next() { return {}; }, return() { return {}; }}; }};
            function looped() { for (const x of it) null.x; }
            function taken() { const [a, b = null.x] = it; }
            """
        )
        for name in ["looped", "taken"] {
            #expect(throws: JSError.self) { try context.evaluate("\(name)()", sourceName: "close.js") }
            #expect(context.takeExceptionDetails()?.frames.compactMap(\.functionName) == [name])
        }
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
            // A call without arguments that another function carries out, in the last registers.
            "const b = f.bind(a); (c => c.call())(b); (c => c.apply())(b); (c => c.call())(b);",
            "const b = f.bind(a, a); (c => c.apply())(b); (c => Reflect.apply(c, a, []))(b);",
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

    @Test(
        "Variables of the global object keep their meaning where a function reads and assigns them again",
        arguments: [
            // Reads and assignments that repeat, with plain data and with objects.
            (
                #"""
                var g = 0, o = null, a = {x: 1}, b = {x: 2};
                function f() { for (var i = 0; i < 5; i++) { g = i; g = g + 1; o = i & 1 ? a : b; } return g + ':' + o.x; }
                f() + ',' + f()
                """#,
                "5:2,5:2"
            ),
            // Updates and compound assignments.
            (
                #"""
                var g = 1, h = 2, s = 'a';
                function f() { g++; ++g; h--; --h; h += g; s += g; g *= 2; return g++ + ':' + h-- + ':' + s; }
                f() + ',' + f() + ',' + g + ':' + h
                """#,
                "6:3:a3,18:9:a39,19:8"
            ),
            // The value of an assignment can run code that changes the variable.
            (
                #"""
                var g = 1;
                function v() { return g * 10; }
                function f() { g = v(); g += v(); return g; }
                f() + ',' + f()
                """#,
                "110,12100"
            ),
            // A variable that is deleted while its new value is computed.
            (
                #"""
                globalThis.g = 1;
                function gone() { delete globalThis.g; return 5; }
                function f() { g = gone(); return typeof g + ':' + g; }
                function strict() { 'use strict'; try { g = gone(); } catch (e) { return e.name; } return 'stored'; }
                f() + ',' + f() + ',' + strict() + ',' + strict()
                """#,
                "number:5,number:5,ReferenceError,ReferenceError"
            ),
            // A property that stops being writable.
            (
                #"""
                var g = 1;
                function f() { g = g + 1; return g; }
                function strict() { 'use strict'; try { g = g + 1; g++; } catch (e) { return e.name; } return g; }
                var r = f() + ',' + f() + ',' + strict();
                Object.defineProperty(globalThis, 'g', {writable: false});
                r + ',' + f() + ',' + f() + ',' + strict() + ',' + strict()
                """#,
                "2,3,5,5,5,TypeError,TypeError"
            ),
            // A property that becomes an accessor, and data again.
            (
                #"""
                globalThis.g = 1; var log = '';
                function f() { g = g + 1; g++; return g; }
                var r = f() + ',' + f();
                Object.defineProperty(globalThis, 'g', {get() { log += 'r'; return 7; }, set(v) { log += 'w' + v; }, configurable: true});
                r += ',' + f() + ',' + f();
                Object.defineProperty(globalThis, 'g', {value: 3, writable: true});
                r + ',' + f() + ',' + log
                """#,
                "3,5,7,7,5,rw8rw8rrw8rw8r"
            ),
            // A property that is deleted and comes back, and one that is only inherited.
            (
                #"""
                globalThis.g = 1;
                function f() { try { return g; } catch (e) { return e.name; } }
                function w() { g = 4; return Object.hasOwn(globalThis, 'g'); }
                var r = f() + ',' + f();
                delete globalThis.g; r += ',' + f() + ',' + f();
                Object.prototype.g = 9; r += ',' + f() + ',' + w() + ',' + f();
                delete Object.prototype.g; delete globalThis.g; globalThis.g = 2;
                r + ',' + f()
                """#,
                "1,1,ReferenceError,ReferenceError,9,true,4,2"
            ),
            // Many more properties arrive in between.
            (
                #"""
                var g = 1;
                function f() { g = g + 1; return g; }
                var r = f() + ',' + f();
                for (var i = 0; i < 40; i++) globalThis['p' + i] = i;
                r += ',' + f(); delete globalThis.p3; r + ',' + f() + ',' + f()
                """#,
                "2,3,4,5,6"
            ),
            // typeof, and a name that does not exist.
            (
                #"""
                var g = 1;
                function f() { return typeof g + typeof missing; }
                function w() { missing2 = 3; missing2++; return missing2; }
                f() + ',' + f() + ',' + w() + ',' + w()
                """#,
                "numberundefined,numberundefined,4,4"
            ),
        ]
    )
    func globalVariables(source: String, expected: String) throws {
        #expect(try JSContext().evaluate(source).description == expected)
    }

    @Test("A declaration of a later script takes the place of a property of the global object")
    func globalDeclarations() throws {
        let context = JSContext()
        #expect(
            try context.evaluate(
                "globalThis.h = 1; function k() { h = h + 1; h++; return h; } k() + ',' + k()"
            ).description == "3,5"
        )
        #expect(
            try context.evaluate("let h = 10; k() + ',' + k() + ',' + globalThis.h").description == "12,14,5"
        )
    }

    @Test("A variable of the global object releases the object that an assignment replaces")
    func globalReferences() throws {
        let context = JSContext()
        _ = try context.evaluate("var held = null, other = {};")
        let function = try function(
            "function (a) { for (let i = 0; i < 3; i++) { held = a; held = other; held = a; held = i; } }",
            in: context
        )
        weak var weakObject: JSObject?
        do {
            let object = JSObject()
            weakObject = object
            _ = try context.interpreter.invoke(function, this: .undefined, [.object(object)])
        }
        #expect(weakObject == nil)
    }

    @Test("Built-ins that take numbers and strings from registers give what their general bodies give")
    func directBuiltins() throws {
        // `Reflect.apply` reaches the general body of each function.
        let result = try JSContext().evaluate(
            #"""
            var numbers = [0, -0, 1, -1, 2.5, -2.5, 0.5, -0.5, 3e9, -3e9, 2 ** 53, NaN, Infinity, -Infinity, undefined, null, true, '7', 'x', {valueOf() { return 4; }}];
            var text = ['', 'abc', 'h\u00e9llo \u65e5\u672c \ud83d\ude00 na\u00efve and more than fifteen bytes', '\ud800x'];
            var places = [0, 1, 2, -1, 1.5, 40, 1e10, NaN, undefined, '1', null, true];
            function same(a, b) { return Object.is(a, b); }
            var bad = [], count = 0;
            function check(label, direct, general) { count++; if (!same(direct, general)) bad.push(label); }
            for (var round = 0; round < 3; round++) {
              for (var i = 0; i < numbers.length; i++) {
                var x = numbers[i];
                check('abs' + i, Math.abs(x), Reflect.apply(Math.abs, Math, [x]));
                check('floor' + i, Math.floor(x), Reflect.apply(Math.floor, Math, [x]));
                check('ceil' + i, Math.ceil(x), Reflect.apply(Math.ceil, Math, [x]));
                check('trunc' + i, Math.trunc(x), Reflect.apply(Math.trunc, Math, [x]));
                check('sqrt' + i, Math.sqrt(x), Reflect.apply(Math.sqrt, Math, [x]));
                check('round' + i, Math.round(x), Reflect.apply(Math.round, Math, [x]));
                check('sin' + i, Math.sin(x), Reflect.apply(Math.sin, Math, [x]));
                check('cos' + i, Math.cos(x), Reflect.apply(Math.cos, Math, [x]));
                check('log' + i, Math.log(x), Reflect.apply(Math.log, Math, [x]));
                check('exp' + i, Math.exp(x), Reflect.apply(Math.exp, Math, [x]));
                check('max1' + i, Math.max(x), Reflect.apply(Math.max, Math, [x]));
                for (var j = 0; j < numbers.length; j++) {
                  var y = numbers[j];
                  check('pow' + i + ',' + j, Math.pow(x, y), Reflect.apply(Math.pow, Math, [x, y]));
                  check('atan2' + i + ',' + j, Math.atan2(x, y), Reflect.apply(Math.atan2, Math, [x, y]));
                  check('imul' + i + ',' + j, Math.imul(x, y), Reflect.apply(Math.imul, Math, [x, y]));
                  check('max' + i + ',' + j, Math.max(x, y), Reflect.apply(Math.max, Math, [x, y]));
                  check('min' + i + ',' + j, Math.min(x, y), Reflect.apply(Math.min, Math, [x, y]));
                  check('max3' + i + ',' + j, Math.max(x, y, 3), Reflect.apply(Math.max, Math, [x, y, 3]));
                  check('min3' + i + ',' + j, Math.min(1, x, y), Reflect.apply(Math.min, Math, [1, x, y]));
                }
              }
              for (var i = 0; i < text.length; i++) {
                var s = text[i];
                // A string that is indexed often has its code units at hand.
                for (var k = -2; k < s.length + 2; k++) check('unit' + i + ',' + k, s.charCodeAt(k), Reflect.apply(''.charCodeAt, s, [k]));
                for (var j = 0; j < places.length; j++) check('at' + i + ',' + j, s.charCodeAt(places[j]), Reflect.apply(''.charCodeAt, s, [places[j]]));
                check('none' + i, s.charCodeAt(), Reflect.apply(''.charCodeAt, s, []));
              }
            }
            var free = ''.charCodeAt, floor = Math.floor, failed = '';
            try { free(0); } catch (e) { failed = e.name; }
            var long = 'a\u00e9\u65e5\u672cx-'.repeat(30), sum = 0;
            for (var n = 0; n < 4; n++) for (var i = 0; i < long.length; i++) sum = (sum + long.charCodeAt(i)) & 65535;
            [bad.join(' '), count > 4000, failed, floor(2.5), Math.max(1, 2, 3), Math.min(3, 2, 1), Math.max(), Math.imul(3, 4, 5), Math.round(-0.4) === 0 && 1 / Math.round(-0.4), 'abc'.charCodeAt(1), sum, long.length].join('|')
            """#
        )
        #expect(result.description == "|true|TypeError|2|3|1|-Infinity|12|-Infinity|98|2048|180")
    }

    @Test("Numbers and Booleans have the parts in memory that the interpreter loop reads and writes")
    func layout() throws {
        #expect(MemoryLayout<JSValue>.stride == 16)
        #expect(MemoryLayout<JSValue>.size == 15)
        #expect(MemoryLayout<JSValueWords>.size == MemoryLayout<JSValue>.size)
        #expect(MemoryLayout<JSValueWords>.stride == 16)
        #expect(MemoryLayout<JSScope.Binding>.stride == 16)
        func words(_ value: JSValue) -> JSValueWords {
            withUnsafeBytes(of: value) { $0.loadUnaligned(as: JSValueWords.self) }
        }
        let nanPayloads: [Double] = [
            .nan, -.nan, .signalingNaN,
            Double(bitPattern: 0x7FF8_0000_0000_0001),
            Double(bitPattern: 0xFFF8_0000_DEAD_BEEF),
        ]
        for number in [0, -0.0, 1.5, -.infinity] + nanPayloads {
            let w = words(.number(number))
            #expect(w.payload.bitPattern == number.bitPattern)
            #expect(w.tag == JSValueWords.numberTag)
            #expect(w.isPlain)
        }
        // NaN canonicalization across distinct NaN bit patterns in JSValueKey and SameValueZero.
        let canonicalHash = withUnsafePointer(to: JSValue.number(.nan)) { JSValueKey.hash($0) }
        for nan in nanPayloads {
            let value = JSValue.number(nan)
            let hash = withUnsafePointer(to: value) { JSValueKey.hash($0) }
            #expect(hash == canonicalHash)
            #expect(JSInterpreter.sameValueZero(value, .number(.nan)))
            #expect(!JSInterpreter.isStrictlyEqual(value, .number(.nan)))
        }
        #expect(words(.boolean(true)).payload.bitPattern & 0xFF == 1)
        #expect(words(.boolean(false)).payload.bitPattern & 0xFF == 0)
        #expect(words(.boolean(true)).tag == JSValueWords.booleanTag)
        for value: JSValue in [.undefined, .null, .string("a"), .object(JSObject())] {
            #expect(words(value).tag >= JSValueWords.otherTags)
        }
        for (value, payload): (JSValue, UInt64) in [(.undefined, 0), (.null, 1)] {
            let w = words(value)
            #expect(w.payload.bitPattern == payload)
            #expect(w.upper == 0)
            #expect(w.high == 0)
            #expect(w.tag == JSValueWords.undefinedTag)
        }
        let object = JSObject()
        #expect(words(.object(object)).tag == JSValueWords.objectTag)
        #expect(
            UInt(words(.object(object)).payload.bitPattern)
                == UInt(bitPattern: Unmanaged.passUnretained(object).toOpaque())
        )
        for value: JSValue in [.undefined, .null, .number(2), .boolean(true)] {
            #expect(words(value).isPlain)
            #expect(words(value).isReferenceFree)
        }
        for value: JSValue in [
            .string("a"), .string("a longer text that has its own storage"), .object(JSObject()),
            .symbol(JSSymbol(nil)), .bigInt(try JSBigInt(1)),
        ] {
            #expect(!words(value).isPlain)
        }
        for value: JSValue in [.string(""), .string("a"), .string("0123456789abc"), .string("héllo!")] {
            #expect(words(value).isInlineString)
            #expect(words(value).isReferenceFree)
        }
        for value: JSValue in [.string("0123456789abcd"), .string("héllo!!")] {
            #expect(!words(value).isInlineString)
            #expect(!words(value).isReferenceFree)
        }
        // inlinePackedASCII matches JSString.packedASCII for 1..13-byte ASCII strings and returns nil elsewhere.
        for length in 1...13 {
            let text = String(repeating: "a", count: length)
            let js = JSString(text)
            let packed = try #require(words(.string(js)).inlinePackedASCII)
            let expected = try #require(js.packedASCII)
            #expect(packed.word0 == expected.word0)
            #expect(packed.word1 == expected.word1)
            #expect(packed.length == expected.length)
        }
        for value: JSValue in [
            .string(""), .string("é"), .string("héllo!"), .string("0123456789abcd"),
            .string("héllo!!"), .undefined, .null, .boolean(true), .number(1),
            .object(object), .symbol(JSSymbol("k")), .bigInt(try JSBigInt(1)),
        ] {
            #expect(words(value).inlinePackedASCII == nil)
        }
        #expect(words(.bigInt(try JSBigInt(1))).isReferenceFree)
        #expect(!words(.bigInt(try JSBigInt(1).shifted(by: try JSBigInt(112), right: false))).isReferenceFree)
        #expect(!words(.object(JSObject())).isReferenceFree)
        #expect(!words(.symbol(JSSymbol(nil))).isReferenceFree)

        // JSValueWords copy and equality invariants across registers, inline/heap payloads, and bindings.
        let samples: [JSValue] = [
            .undefined, .null, .boolean(false), .boolean(true),
            .number(0), .number(-0.0), .number(42.5), .number(.nan),
            .string(""), .string("short13bytes!"), .string("fourteen14byte"),
            .string("héllo!"), .string("héllo!!"),
            .bigInt(try JSBigInt(0)), .bigInt(JSBigInt(bitPattern: UInt64.max, signed: false)),
            .object(object), .symbol(JSSymbol("k")),
        ]
        let buffer = UnsafeMutablePointer<JSValue>.allocate(capacity: samples.count)
        defer {
            buffer.deinitializeRegisters(count: samples.count)
            buffer.deallocate()
        }
        for (index, sample) in samples.enumerated() {
            withUnsafePointer(to: sample) { (buffer + index).initializeCopy(of: $0) }
            #expect(words(buffer[index]).isSame(as: words(sample)))
        }
        // Writing plain values to a JSScope.Binding preserves byte 15 (flags).
        var binding = JSScope.Binding(value: .undefined, initialized: true, mutable: true, lexical: true)
        let originalFlags = binding.flags
        withUnsafeMutablePointer(to: &binding) { ptr in
            ptr.valueStorage.setNumber(123.5)
            #expect(ptr.pointee.flags == originalFlags)
            ptr.valueStorage.setBoolean(true)
            #expect(ptr.pointee.flags == originalFlags)
            ptr.valueStorage.setNull()
            #expect(ptr.pointee.flags == originalFlags)
            ptr.valueStorage.setUndefined()
            #expect(ptr.pointee.flags == originalFlags)
        }
    }

    @Test("Compact 16-byte JSValue preserves BigInt 112-bit boundary, string keys, sets, and cycles")
    func compactValueBoundariesAndCycles() throws {
        let context = JSContext()
        let result = try context.evaluate(
            #"""
            const lim = 1n << 111n;
            const maxSmall = lim - 1n;
            const minSmall = -lim;
            const overPos = lim;
            const underNeg = -lim - 1n;
            const negMin = -minSmall;
            const addCross = maxSmall + 1n;
            const subCross = minSmall - 1n;
            const mulCross = (1n << 56n) * (1n << 56n);
            const mulNeg = (-1n << 56n) * (1n << 55n);
            const backIn = overPos - 1n;
            const bitCheck = ((maxSmall & minSmall) === 0n) && ((maxSmall | minSmall) === -1n)
                && ((maxSmall ^ minSmall) === -1n) && ((minSmall >> 111n) === -1n);

            // 13..17 byte ASCII property keys (inline/narrow/PackedASCII boundary).
            const obj = {
                abcdefghijklm: 13,
                abcdefghijklmn: 14,
                abcdefghijklmno: 15,
                abcdefghijklmnop: 16,
                abcdefghijklmnopq: 17,
            };
            const keysSum = obj.abcdefghijklm + obj.abcdefghijklmn + obj.abcdefghijklmno
                + obj.abcdefghijklmnop + obj.abcdefghijklmnopq;

            // Exercise small Set and Map capacities (1..12) to verify slot-buffer hash layout.
            const sets = [];
            for (let n = 1; n <= 12; n++) {
                const s = new Set();
                for (let i = 0; i < n; i++) s.add("k" + i);
                sets.push(s.size);
            }
            const m = new Map();
            m.set(NaN, 1);
            m.set(0 / 0, 2);
            m.set(Number("NaN"), 3);

            [
                negMin === overPos,
                addCross === overPos,
                subCross === underNeg,
                mulCross === (1n << 112n),
                mulNeg === -(1n << 111n),
                backIn === maxSmall,
                bitCheck,
                keysSum,
                sets.join(","),
                m.size,
                m.get(NaN),
                Object.is(NaN, -NaN),
            ].join("|");
            """#
        )
        #expect(
            result.description == "true|true|true|true|true|true|true|75|1,2,3,4,5,6,7,8,9,10,11,12|1|3|true"
        )

        // Reference cycle collection through objects, arrays, Sets, Maps, and closures.
        _ = try context.evaluate(
            #"""
            for (let i = 0; i < 64; i++) {
                const a = { label: "fourteen14byte", small: "ok", n: 1n << 111n };
                const b = [a, "héllo!!", 1n << 110n];
                const s = new Set([a, b]);
                const mp = new Map([[a, b]]);
                a.self = b;
                a.set = s;
                a.map = mp;
                a.fn = () => a;
            }
            """#
        )
        let collected = context.collectCycles()
        #expect(collected.reclaimed >= 64)
    }

    @Test("fast paths preserve semantics for instanceof, spread, iteratorRest, arguments, and loop captures")
    func allocAndCallFastPathEdgeCases() throws {
        let result = try JSContext().evaluate(
            #"""
            (() => {
                // instanceof with lazy length/name/prototype and object-valued destination register.
                function Base(n) { this.n = n; }
                function Sub(n) { Base.call(this, n); }
                Sub.prototype = Object.create(Base.prototype, { constructor: { value: Sub } });
                let instHits = 0;
                for (let i = 0; i < 20; i++) {
                    const s = new Sub(i);
                    instHits += (s instanceof Base ? 1 : 0);
                }
                // Overridden Symbol.hasInstance on a constructor subclass must bypass fast path.
                class Custom {
                    static [Symbol.hasInstance](x) { return x === 'yes'; }
                }
                const customOk = ('yes' instanceof Custom) && !(new Custom() instanceof Custom);

                // Single-spread call with dense array, non-array Set, and patched Array.prototype[Symbol.iterator].
                const nums = [3, 9, 2];
                const denseMax = Math.max(...nums);
                const setMax = Math.max(...new Set([4, 11, 7]));
                const origIter = Array.prototype[Symbol.iterator];
                Array.prototype[Symbol.iterator] = function* () {
                    for (let i = 0; i < this.length; i++) yield this[i] * 10;
                };
                const patchedCall = Math.max(...nums);
                const patchedSpread = [...nums].join(',');
                const [px, , ...pr] = [1, 2, 3, 4];
                Array.prototype[Symbol.iterator] = origIter;

                // Single-spread call must evaluate ArgumentListEvaluation before IsCallable.
                let spreadErr;
                try {
                    const x = 1;
                    x(...{ [Symbol.iterator]() { throw "iter"; } });
                } catch (e) {
                    spreadErr = e;
                }

                // Multi-arg spread with patched Array.prototype[Symbol.iterator] must invoke the
                // iterator only once (for `[2, 3]`, never on the compiler's internal temp array).
                let iterCalls = 0;
                Array.prototype[Symbol.iterator] = function* () {
                    iterCalls++;
                    for (let i = 0; i < this.length; i++) yield this[i] * 10;
                };
                const foo = (...args) => args.join(',');
                const multiSpread = foo(1, ...[2, 3]) + ':' + iterCalls;
                Array.prototype[Symbol.iterator] = origIter;

                // Dense array iteratorRest including empty rest and sparse array with inherited hole.
                const [dx, , ...dr] = [10, 20, 30, 40];
                const [, , ...emptyRest] = [1, 2];
                const protoHole = [1, , 3];
                Object.setPrototypeOf(protoHole, { 1: 99, __proto__: Array.prototype });
                const [hx, ...hr] = protoHole;

                // Unmapped arguments[i], strict arguments, mapped aliasing, deleted and getter arguments[i].
                function unmapped() {
                    let s = 0;
                    for (let i = 0; i < arguments.length; i++) s += arguments[i];
                    return s + (arguments[99] === undefined ? 0 : 1000);
                }
                function strictArgs(a, b) {
                    "use strict";
                    a = 100;
                    return arguments[0] + arguments[1];
                }
                function mappedArgs(a) {
                    a = 42;
                    const before = arguments[0];
                    arguments[0] = 77;
                    return before + ':' + a;
                }
                function mutatedArgs(a, b) {
                    delete arguments[0];
                    Object.defineProperty(arguments, 1, { get: () => 55 });
                    return String(arguments[0]) + ':' + arguments[1];
                }

                // Loop-capture scope pooling with closures mutating captured `i`.
                const readers = [];
                const writers = [];
                for (let i = 0; i < 600; i++) {
                    readers.push(() => i);
                    writers.push(() => ++i);
                }
                const readBefore = readers[0]() + readers[599]();
                const writeRes = writers[0]() + writers[599]();
                const readAfter = readers[0]() + readers[599]();

                return [
                    instHits,
                    customOk,
                    denseMax,
                    setMax,
                    patchedCall,
                    patchedSpread,
                    spreadErr,
                    multiSpread,
                    px + ':' + pr.join(','),
                    dx + ':' + dr.join(','),
                    emptyRest.length,
                    hx + ':' + hr.join(','),
                    unmapped(1, 2, 3, 4),
                    strictArgs(1, 2),
                    mappedArgs(5),
                    mutatedArgs(1, 2),
                    readBefore + ':' + writeRes + ':' + readAfter,
                ].join('|');
            })();
            """#
        )
        #expect(
            result.description
                == "20|true|9|11|90|30,90,20|iter|1,20,30:1|10:30,40|10:30,40|0|1:99,3|10|3|42:77|undefined:55|599:601:601"
        )
    }
}
