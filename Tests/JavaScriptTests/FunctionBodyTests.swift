import Testing

@testable import JavaScript

@Suite("Function bodies")
struct FunctionBodyTests {
    @Test("Bindings, captures and parameters", arguments: [false, true])
    func bindings(traced: Bool) throws {
        let context = JSContext()
        if traced { context.enableSourceTracking() }
        let result = try context.evaluate(
            """
            (function () {
              const out = [];
              function early(read) { try { if (read) return later; let later = 1; return later; } catch (e) { return e.name; } }
              out.push(early(true), early(false), early(true));
              function loops() { const f = []; for (let i = 0; i < 3; i++) { f.push(() => i); i += 0; } return f.map(g => g()).join(''); }
              out.push(loops());
              function shared() { var f = []; for (var i = 0; i < 3; i++) f.push(() => i); return f.map(g => g()).join(''); }
              out.push(shared());
              function defaults(a, b = () => a, c = a + 1) { var a; const before = a; a = 9; return [before, b(), c].join(':'); }
              out.push(defaults(1));
              function mapped(a) { arguments[0] = 5; const first = a; a = 6; return first + ':' + arguments[0] + ':' + arguments.length; }
              out.push(mapped(1, 2));
              function strict(a) { 'use strict'; arguments[0] = 5; return a + ':' + arguments[0]; }
              out.push(strict(1));
              function constant() { const c = 1; try { c = 2; } catch (e) { return e.name + c; } }
              out.push(constant());
              function counter() { let n = 0; return { up() { return ++n; }, get n() { return n; } }; }
              const x = counter(), y = counter(); x.up(); x.up(); y.up();
              out.push(x.n + ':' + y.n);
              return out.join();
            })()
            """
        )
        #expect(
            result.description == "ReferenceError,1,ReferenceError,012,333,1:1:2,5:6:2,1:5,TypeError1,2:1"
        )
    }

    @Test("Closures find their names in records of every size and depth", arguments: [false, true])
    func capturedNames(traced: Bool) throws {
        let context = JSContext()
        if traced { context.enableSourceTracking() }
        let result = try context.evaluate(
            """
            var g = 'outer';
            (function () {
              const out = [];
              function early(a = g) { function g() {} return typeof a + typeof (() => g)(); }
              out.push(early(), early());
              function one() { var a = 1; return () => a; }
              function many() { var a = 1, b = 2, c = 3, d = 4, e = 5, f = 6, h = 7, i = 8, j = 9; return () => a + b + c + d + e + f + h + i + j; }
              let total = 0;
              for (var n = 0; n < 6; n++) { total += one()() + many()(); (function () { var z = n; (function () { total += z; })(); })(); }
              out.push(total);
              function shadow() { var v = 'f'; { let v = 'b'; { let v = 'c'; var c = () => v; } var b = () => v; } var f = () => v; return c() + b() + f(); }
              out.push(shadow(), shadow());
              function blocks(k) { var fs = []; { function dup() { return 1; } function dup() { return 2; } fs.push(() => dup()); }
                switch (k) { case 1: let s = 's' + k; fs.push(() => s); break; default: function inSwitch() { return 'd'; } fs.push(() => inSwitch()); }
                for (let i = 0; i < 2; i++) { let q = i * 2; fs.push(() => i + ':' + q); i += 0; }
                try { throw k; } catch (err) { fs.push(() => err); }
                return fs.map(f => f()).join(''); }
              out.push(blocks(1), blocks(2));
              function late() { var r = []; var read = () => { try { return v; } catch (e) { return e.name; } }; r.push(read()); let v = 1; r.push(read()); return r.join(''); }
              out.push(late(), late());
              function counter() { var n = 0; function up() { return ++n; } return up; }
              const x = counter(), y = counter(); x(); x(); y();
              out.push(x() + ':' + y());
              function long(aNameOfMoreThanSixteenBytes) { let é = 1, n = 2; return () => (aNameOfMoreThanSixteenBytes += é) + n; }
              const add = long(1), other = long(5); add();
              out.push(add() + ':' + other());
              return out.join();
            })()
            """
        )
        #expect(
            result.description
                == "stringfunction,stringfunction,291,cbf,cbf,2s10:01:21,2d0:01:22,ReferenceError1,ReferenceError1,3:2,5:8"
        )
    }

    @Test("A parameter list does not see what the body declares", arguments: [false, true])
    func parameterListsLookPastBody(traced: Bool) throws {
        let context = JSContext()
        if traced { context.enableSourceTracking() }
        let result = try context.evaluate(
            """
            (function () {
              const name = 'outer', show = value => typeof value === 'function' ? value.name : value;
              return [
                (a = name) => { let name = 1; return a; },
                (a = name) => { var name = 1; return a; },
                (a = () => name) => { const name = 1; return a(); },
                ({ a = `${name}` } = {}, [b] = [a]) => { function name() {} return b; },
                (a = new (class { value = name })().value) => { class name {} return a; },
                (name, a = () => name) => { var name = 1; return a(); },
                function own(a = own) { var own = 1; return a; },
                function own(a = () => own) { let own = 1; return a(); },
                function own(a = () => own) { { function own() { return 1; } } return a(); },
                function own(a = class { static value = own }) { class own {} return a.value; },
                function own(a = () => own) { return [...function* own(b = a()) { var own; yield b; }()][0]; },
                function () { return [...function* own(a = () => own) { var own = 1; yield a(); }()][0]; },
              ].map(f => show(f())).join();
            })()
            """
        )
        #expect(result.description == "outer,outer,outer,outer,outer,,own,own,own,own,own,own")
    }

    @Test("A function expression reaches its own name from everywhere inside it", arguments: [false, true])
    func ownNames(traced: Bool) throws {
        let context = JSContext()
        if traced { context.enableSourceTracking() }
        let result = try context.evaluate(
            """
            var own = 'outer', code = 'typeof own';
            (function () {
              const out = [];
              for (let i = 0; i < 2; i++) {
                const functions = [
                  function own() { return typeof own; },
                  function own() { return (() => typeof own)(); },
                  function own(a = typeof own) { return a; },
                  function own() { return eval('typeof own'); },
                  function own() { return (() => eval('typeof own'))(); },
                  function own() { own = 1; return typeof own; },
                  function own() { 'use strict'; try { own = 1; } catch (e) { return e.name; } },
                  function own() { return new (class { value = typeof own })().value; },
                  function own() { return `${{ [typeof own]: 1 }.function}`; },
                  function own() { return [...function* own() { yield typeof own; }()][0]; },
                  function own() { var own; return typeof own; },
                  function own(own) { return typeof own; },
                  function own() { { let own = 1; return typeof own; } },
                  function own() { return Function('return typeof own')(); },
                  function own() { return (0, eval)(code); },
                  function own() { return i; },
                  function own() { return own.name + own.length; },
                  function other() { return typeof own; },
                ];
                out.push(functions.map(f => f()).join());
              }
              return out[0].replace(',0,', ',1,') === out[1] ? out[0] : out.join(' ');
            })()
            """
        )
        #expect(
            result.description
                == "function,function,function,function,function,function,TypeError,function,1,function,"
                + "undefined,undefined,number,string,string,0,own0,string"
        )
    }

    @Test("Labels, finally, switch and evaluation order", arguments: [false, true])
    func control(traced: Bool) throws {
        let context = JSContext()
        if traced { context.enableSourceTracking() }
        let result = try context.evaluate(
            """
            (function () {
              const out = [];
              function labels() { let log = ''; outer: for (let i = 0; i < 3; i++) { for (let j = 0; j < 3; j++) { if (j === 1) continue outer; if (i === 2) break outer; log += i + '' + j + ' '; } } return log.trim(); }
              out.push(labels());
              function completion(mode) { const log = []; for (const step of [1, 2]) { try { log.push(step); if (mode === 0) return log.join(''); if (mode === 1) continue; if (mode === 2) throw 'x'; break; } catch (e) { log.push(e); } finally { log.push('f'); if (mode === 3) return 'o' + log.join(''); } } return log.join(''); }
              out.push(completion(0), completion(1), completion(2), completion(3), completion(4));
              function pick(v) { let log = ''; switch (v) { case 1: log += 'a'; case 2: log += 'b'; break; default: log += 'd'; case NaN: log += 'n'; case '1': log += 's'; } return log; }
              out.push(pick(1), pick(2), pick('1'), pick(NaN), pick(-0), pick(1.5));
              function zero(v) { switch (v) { case 0: return 'z'; case 1: return 'o'; } return 'none'; }
              out.push(zero(-0), zero('0'), zero(true));
              function order() { const log = []; const o = { get f() { log.push('f'); return (...a) => a.length; } }; const n = (log.push('b'), o).f((log.push(1), 1), ...(log.push(2), [2, 3])); return log.join('') + n; }
              out.push(order());
              return out.join();
            })()
            """
        )
        #expect(result.description == "00 10,1,1f2f,1xf2xf,o1f,1f,ab,b,s,dns,dns,dns,z,none,none,bf123")
    }

    @Test("An expression keeps the values it read when its variables are replaced", arguments: [false, true])
    func replacedVariables(traced: Bool) throws {
        let context = JSContext()
        if traced { context.enableSourceTracking() }
        let result = try context.evaluate(
            """
            (function () {
              const out = [];
              function keyReplaces() { var a = [1, 2], b = [7, 8]; var i = { toString() { a = b; return '1'; } }; return a[i] + ':' + a[1]; }
              function countsOnce() { var a = [5, 6, 7], i = 0; var x = a[i++] + a[i++]; return x + ':' + i; }
              function numberBase() { var x = 1; return String(x[x++]) + x; }
              function valueReplaces() { var a = [0], keep = a; a[0] = (a = [9], 4); return keep[0] + ':' + a[0]; }
              function copies() { var a = [0, 0], v = { n: 1 }; a[0] = v; a[1] = a[0]; v = null; return a[1].n; }
              function getterReplaces() { var o = { get p() { o = { p: 2 }; return 1; } }; return o.p + ':' + o.p; }
              function closureIndex() { var a = [4, 5, 6], i = 0; var next = () => a[i++]; var set = (k, v) => { a[k] = v; }; set(0, next() + next()); return a.join('') + i; }
              function holes() { var a = [1, , 3]; var i = 1; var j = 5; return String(a[i]) + a[j] + a[-1]; }
              function typed() { var u = new Uint8Array(2); var i = 1; u[i] = 300; return u[i] + ':' + u[0]; }
              function strings() { var s = 'abc', i = 1; return s[i] + s[i++] + s[i] + i; }
              function calleeGone() { var f = function (n) { f = null; return n * 2; }; return f(f ? 3 : 0) + ':' + f; }
              function memberWrite() { var o = { x: 1 }, keep = o; o.x = (o = { x: 5 }, 2); return keep.x + ':' + o.x; }
              function frozen() { 'use strict'; var a = Object.freeze([1]); var i = 0; try { a[i] = 2; } catch (e) { return e.name + a[0]; } }
              function sparse() { var a = []; var i = 3; a[i] = 1; return a.length + ':' + (1 in a); }
              out.push(keyReplaces(), countsOnce(), numberBase(), valueReplaces(), copies(), getterReplaces(), closureIndex(), holes(), typed(), strings(), calleeGone(), memberWrite(), frozen(), sparse());
              return out.join();
            })()
            """
        )
        #expect(
            result.description
                == "2:8,11:2,undefined2,4:9,1,1:2,9562,undefinedundefinedundefined,44:0,bbc2,6:null,2:5,TypeError1,4:false"
        )
    }

    @Test("call, apply, Reflect.apply and bound functions pass on their arguments", arguments: [false, true])
    func forwardedCalls(traced: Bool) throws {
        let context = JSContext()
        if traced { context.enableSourceTracking() }
        let result = try context.evaluate(
            """
            (function () {
              const out = [];
              function add(a, b) { return (this && this.base || 0) + a + b; }
              const holder = { base: 1 };
              function strictThis() { 'use strict'; return typeof this; }
              function sloppyThis() { return typeof this; }
              function count() { return arguments.length; }
              function rest(...r) { return r.join('+'); }
              let log = [];
              const t = (tag, v) => { log.push(tag); return v; };
              out.push(add.call(t('t', holder), t('a', 1), t('b', 2), t('c', 3)) + log.join('')); log = [];
              out.push([add.apply(t('t', holder), [t('a', 1), t('b', 2)]), add.apply(holder, [1]), add.apply(holder), add.apply(holder, null), add.apply(null, [1, 2])].join('/') + log.join('')); log = [];
              out.push([Reflect.apply(t('f', add), t('t', holder), [t('a', 1), t('b', 2)]), Reflect.apply(add, undefined, { length: 2, 0: 5, 1: 6 })].join('/') + log.join('')); log = [];
              const bound = add.bind(holder, 10), twice = bound.bind(null, 20), full = add.bind(holder, 1, 2, 3);
              out.push([bound(1), bound(), twice(), twice(99), full(4)].join('/'));
              out.push([strictThis.call(1), sloppyThis.call(1), strictThis.call(), sloppyThis.call(), strictThis.apply(null, []), Reflect.apply(sloppyThis, 's', [])].join('/'));
              out.push([count.call(null, 1, 2, 3), count.apply(null, [1, 2]), Reflect.apply(count, null, [1]), rest.call(null, 1, 2), rest.apply(null, [3, 4]), Reflect.apply(rest, null, [5, 6]), count.bind(null, 1)(2, 3)].join('/'));
              out.push([Math.max.call(null, 1, 5, 3), Math.max.apply(null, [4, 2]), Array.prototype.slice.call([1, 2, 3], 1).join(''), Object.prototype.hasOwnProperty.call(holder, 'base')].join('/'));
              const name = f => { try { return f(); } catch (e) { return e.name[0]; } };
              class K { constructor() { this.v = 1; } }
              out.push([() => Function.prototype.call.call(1), () => add.apply(holder, 5), () => Reflect.apply(1, null, []), () => Reflect.apply(add, null), () => Reflect.apply(add, null, 3), () => K.call({}), () => K.apply({}, []), () => Reflect.apply(K, {}, []), () => K.bind(null)()].map(name).join(''));
              let self = function (n) { self = null; return n + 1; };
              out.push(self.call(null, 1)); self = function (n) { self = null; return n + 2; }; out.push(Reflect.apply(self, null, [1]));
              const original = Function.prototype.call; Function.prototype.call = function () { return 'patched'; };
              try { out.push(add.call(holder, 1, 2)); } finally { Function.prototype.call = original; } out.push(add.call(holder, 1, 2));
              out.push([add.apply(holder, [, 2]), add.apply(holder, [...[1, 2]]), count.apply(null, { get length() { log.push('L'); return 1; }, get 0() { log.push('0'); return 7; } })].join('/') + log.join(''));
              function down() { return down.call(null); }
              out.push(name(down));
              return out.join();
            })()
            """
        )
        #expect(
            result.description
                == "4tabc,4/NaN/NaN/NaN/3tab,4/11ftab,12/NaN/31/31/4,number/object/undefined/object/object/object,"
                + "3/2/1/1+2/3+4/5+6/3,5/4/23/true,TTTTTTTTT,2,3,patched,4,NaN/4/1L0,R"
        )
    }

    @Test(
        "Compound assignment and switch follow the order and the equality of the language",
        arguments: [false, true]
    )
    func compoundAndSwitch(traced: Bool) throws {
        let context = JSContext()
        if traced { context.enableSourceTracking() }
        let result = try context.evaluate(
            """
            (function () {
              const out = [];
              // Compound assignment reads the variable before the operand runs and stores afterwards.
              function reg() { var x = 1; x += (x = 10, 2); var s = 'a'; s += 1; s += s; var o = { valueOf() { x = 100; return 5; } }; x -= o; var n = 7; n %= 4; n <<= 3; n **= 2; return [x, s, n].join(':'); }
              function cap() { var x = 1, s = 'a'; var f = () => { x += (x = 10, 2); s += 1; s += s; var o = { valueOf() { x = 100; return 5; } }; x -= o; x *= 2; return x + s; }; return f(); }
              function constant() { const c = 1; let log = ''; try { c += (log += 'e', 1); } catch (e) { log += e.name; } const f = () => { try { c -= (log += 'e', 1); } catch (e) { log += e.name; } }; f(); return log + c; }
              function tdz() { try { (() => { v += 1; })(); let v = 1; return v; } catch (e) { return e.name; } }
              function big() { var b = 1n; b += 2n; var f = () => { b *= 3n; }; f(); try { b += 1; } catch (e) { return String(b) + e.name; } }
              function order() { var log = []; var x = 1; var f = () => { x = (log.push('v'), 2); }; f(); var k = 1; var g = () => { k = k + (k = 5); return k; }; return log.join('') + x + g(); }
              function global() { try { undeclaredName += 1; } catch (e) { return e.name; } }
              // Switch on integer literals, negative zero, fractions, values outside the table and other types.
              function dense(v) { switch (v) { case 3: return 'c'; case 1: return 'a'; case 2: return 'b'; case -1: return 'm'; case 0: return 'z'; case 1: return 'dup'; default: return 'd'; } }
              function sparse(v) { switch (v) { case 1: return 'a'; case 1000000: return 'M'; case 0.5: return 'h'; } return 'n'; }
              function fall(v) { var r = ''; switch (v) { case 0: r += '0'; case 1: r += '1'; break; default: r += 'd'; case 2: r += '2'; } return r; }
              out.push(reg(), cap(), constant(), tdz(), big(), order(), global());
              out.push([3, 1, 2, -1, 0, -0, 4, -2, 1.5, NaN, Infinity, 9.3e18, -9.3e18, '1', true, null, undefined, 1n].map(dense).join(''));
              out.push([1, 1000000, 0.5, 2, '1'].map(sparse).join(''), [0, 1, 2, 3].map(fall).join('|'));
              // Located statements, plain keys with arithmetic and member writes.
              function keys() { var a = [1, 2, 3, 4], i = 5, t = 0; t += a[i & 3]; t += a[i - 3]; a[i & 1] = 9; var o = { p: 1 }, q = o; o.p = a[1]; q.r = o; return t + ':' + a.join('') + o.p + (q.r === o); }
              out.push(keys());
              return out.join();
            })()
            """
        )
        #expect(
            result.description
                == "-2:a1a1:576,-4a1a1,eTypeErroreTypeError1,ReferenceError,9TypeError,v26"
                + ",ReferenceError,cabmzzdddddddddddd,aMhnn,01|1|2|d2,5:19349true"
        )
    }

    @Test(
        "Indexing a string finds the same code units however often it is indexed",
        arguments: [false, true]
    )
    func stringIndexing(traced: Bool) throws {
        let context = JSContext()
        if traced { context.enableSourceTracking() }
        let result = try context.evaluate(
            """
            (function () {
              const out = [];
              // Indexing a string that is not ASCII, before and after it has been indexed often.
              var plain = 'ab\\u00e9\\u65e5\\u672c-\\ud83d\\ude00z', long = '';
              for (var i = 0; i < 40; i++) long += plain + i;
              function scan(s) { var t = 0; for (var i = -2; i < s.length + 2; i++) { var c = s.charCodeAt(i); t = (t * 31 + (c === c ? c : 7)) % 1000003; } return t; }
              function probe(s) {
                var n = s.length;
                return [s.charCodeAt(0), s.charCodeAt(n - 1), s.charCodeAt(n), s.charCodeAt(-1), s.charCodeAt(2.9), s.charCodeAt('3'), s.charCodeAt(NaN), s.charCodeAt(Infinity),
                  s.charAt(3), s.charAt(n), s.charAt(-1), s[2], s[n], s[6].charCodeAt(0), s[7].charCodeAt(0), s.codePointAt(6), s.codePointAt(7), s.codePointAt(n), s.at(-1), s.at(-n), s.at(n), s.charAt(6) + s.charAt(7) === '\\ud83d\\ude00'].join('|');
              }
              out.push(probe(plain), probe(long));
              for (var round = 0; round < 3; round++) out.push(scan(long), scan(plain));
              out.push(probe(long), probe(plain));
              // Two long strings indexed in turn, and a string made from the indexed one.
              var other = long.split('').reverse().join('') + '\\u00e5';
              var mixed = 0;
              for (var i = 0; i < long.length; i++) mixed = (mixed * 7 + long.charCodeAt(i) - other.charCodeAt(i) + 65536) % 1000003;
              out.push(mixed, scan(other), scan(long + 'x'), scan(long.slice(3)), probe(other).length);
              return out.join();
            })()
            """
        )
        #expect(
            result.description
                == "97|122|NaN|NaN|233|26085|97|NaN|日|||é||55357|56832|128512|56832||z|a||true,97|57|NaN"
                + "|NaN|233|26085|97|NaN|日|||é||55357|56832|128512|56832||9|a||true,217042,221558,21704"
                + "2,221558,217042,221558,97|57|NaN|NaN|233|26085|97|NaN|日|||é||55357|56832|128512|5683"
                + "2||9|a||true,97|122|NaN|NaN|233|26085|97|NaN|日|||é||55357|56832|128512|56832||z|a||t"
                + "rue,216139,874947,836884,358819,74"
        )
    }

    @Test(
        "Primitives find their methods, and built-in functions their arguments, at each call",
        arguments: [false, true]
    )
    func primitiveMethods(traced: Bool) throws {
        let context = JSContext()
        if traced { context.enableSourceTracking() }
        let result = try context.evaluate(
            """
            (function () {
              const out = [];
              // Methods of primitives are found on the prototype of their type, as it is at the call.
              'use strict';
              var s = 'a\\u00e9b', n = 5.5;
              out.push(s.charCodeAt(1), n.toFixed(0), s.length, s[1], s.constructor === String, n.constructor === Number, typeof s.hasOwnProperty, s.missing, n.missing);
              var kept = String.prototype.charCodeAt, keptFixed = Number.prototype.toFixed;
              String.prototype.charCodeAt = function (i) { return typeof this + i; };
              Number.prototype.toFixed = function () { return typeof this; };
              out.push(s.charCodeAt(1), n.toFixed(0));
              Object.defineProperty(String.prototype, 'charCodeAt', { get() { 'use strict'; return function () { return 'g' + typeof this; }; }, configurable: true });
              out.push(s.charCodeAt(1));
              delete String.prototype.charCodeAt;
              try { out.push(s.charCodeAt(1)); } catch (e) { out.push(e.name); }
              String.prototype.charCodeAt = kept; Number.prototype.toFixed = keptFixed;
              Object.defineProperty(String.prototype, 'charCodeAt', { enumerable: false });
              Object.defineProperty(Number.prototype, 'twice', { get() { 'use strict'; return typeof this + this * 2; }, configurable: true });
              String.prototype.shout = function () { 'use strict'; return typeof this + this.toUpperCase(); };
              out.push(s.charCodeAt(1), n.toFixed(0), n.twice, s.shout(), (7).twice);
              delete Number.prototype.twice; delete String.prototype.shout;
              // Built-in functions get their own arguments, also when calls nest, fail or keep the list.
              function sum() { var t = 0; for (var i = 0; i < arguments.length; i++) t += arguments[i]; return t; }
              var bound = sum.bind(null, 1, 2), of = Array.of(4, 5, 6), cat = [0].concat([1], 2, [3, [4]]);
              out.push(Math.max(Math.min(1, 2), Math.abs(-3), Math.pow(2, 3)), bound(3), of.join(''), cat.length, String.fromCharCode(97, 98, 99));
              try { Math.max(1, (function () { throw new RangeError('x'); })(), 3); } catch (e) { out.push(e.name); }
              out.push(Math.max(1, 2, 3), bound(4), of.join(''), JSON.stringify({ a: [1, { b: 2 }] }, null, 1).length);
              function depth(k) { return k === 0 ? 0 : 1 + Math.max(depth(k - 1), [k].map(function (v) { return Math.min(v, 0); })[0]); }
              out.push(depth(6), Object.assign({}, { a: 1 }, { b: 2 }).b, [3, 1, 2].sort(function (a, b) { return Math.sign(a - b); }).join(''), bound(5), Reflect.apply(Math.max, null, [1, 9]), Math.max.call(null, 2, 8), Math.max.apply(null, [3, 7]));
              var kept2 = []; [1, 2, 3].forEach(function (v) { kept2.push(sum.bind(null, v, Math.max(v, 2))); });
              out.push(kept2.map(function (f) { return f(Math.min(1, 9)); }).join(''));
              return out.join();
            })()
            """
        )
        #expect(
            result.description
                == "233,6,3,é,true,true,function,,,object1,object,gstring,TypeError,233,6,number11,strin"
                + "gAÉB,number14,8,6,456,5,abc,RangeError,3,7,456,37,6,2,123,8,9,8,7,457"
        )
    }

    @Test(
        "Integer keys of objects and keys that run code follow the order of the language",
        arguments: [false, true]
    )
    func integerKeys(traced: Bool) throws {
        let context = JSContext()
        if traced { context.enableSourceTracking() }
        let result = try context.evaluate(
            """
            (function () {
              const out = [];
              // Integer keys of ordinary objects: own, inherited, accessors, frozen objects and key order.
              var o = {}; o[2] = 'b'; o[0] = 'a'; o.x = 1; o[10] = 'c'; o[1.5] = 'h'; o[-1] = 'n'; o['01'] = 'z';
              out.push(Object.keys(o).join('|'), o[2], o[0], o[10], o[3], o[1.5], o[-1], o[1], o['2'], JSON.stringify(o));
              var proto = { 5: 'p', get 6() { return 'g' + (this === child); }, set 7(v) { log.push('set' + v); } }, log = [];
              var child = Object.create(proto); child[4] = 'own';
              out.push(child[4], child[5], child[6], child[8]); child[7] = 1; child[5] = 'shadow'; out.push(log.join(), child[5], proto[5], Object.keys(child).join('|'));
              var frozen = Object.freeze({ 1: 'f' }); frozen[1] = 'x'; frozen[2] = 'y'; out.push(frozen[1], frozen[2]);
              (function () { 'use strict'; try { frozen[1] = 'x'; } catch (e) { out.push(e.name); } try { frozen[3] = 'x'; } catch (e) { out.push(e.name); } })();
              var ro = {}; Object.defineProperty(ro, 1, { value: 'r', writable: false, enumerable: false }); ro[1] = 'w'; out.push(ro[1], Object.keys(ro).length);
              var guarded = Object.create(Object.defineProperty({}, 3, { value: 'locked', writable: false })); guarded[3] = 'no'; out.push(guarded[3], Object.keys(guarded).length);
              var counted = Object.create(null); for (var i = 0; i < 20; i++) counted[i * 7] = i; var t = 0; for (var k in counted) t = t * 3 + counted[k]; out.push(t % 100003, counted[133], counted[134]);
              delete o[2]; out.push(o[2], 2 in o, Object.keys(o).join('|'));
              var big = {}; big[4294967294] = 'm'; big[4294967295] = 'M'; big[1e21] = 'e'; out.push(big[4294967294], big[4294967295], big[1e21], Object.keys(big).join('|'));
              // Keys that run code: evaluated once, in order, with the object that the variable held.
              var a = [10, 20, 30, 40], b = [3, 2, 1, 0], pc = 0, order = [];
              function f(v) { order.push('f' + v); return v; }
              out.push(a[b[1]], a[pc++ & 3], a[pc++ & 3], a[f(3)], a[b[b[0]]], pc);
              a[b[2]] = 'w'; a[pc++ & 3] = f('v'); a[f(0)] = f('u'); out.push(a.join(), order.join(''), pc);
              var holder = [1, 2, 3], swapped = holder[(holder = [7, 8, 9], 1)]; out.push(swapped, holder[1]);
              var target = [0, 0, 0], kept = target; target[(target = [5, 5, 5], 2)] = 'k'; out.push(kept.join(''), target.join(''));
              var keyed = { toString() { order.push('k'); return '1'; } }; var m = [4, 5, 6]; out.push(m[keyed], order.join('')); m[keyed] = (order.push('v'), 9); out.push(m.join(''), order.join(''));
              var total = 0; for (var i = 0; i < 4; i++) total += a.length + b[b[i]] * 2 + [1, 2, 3, 4][b[i]]; out.push(total);
              // Dispatch through an object with integer keys.
              var table = {}; table[1] = function () { return 'one'; }; table[2] = function () { return this === table; }; out.push(table[1](), table[2](), typeof table[3]);
              try { table[3](); } catch (e) { out.push(e.name); }
              return out.join();
            })()
            """
        )
        #expect(
            result.description
                == "0|2|10|x|1.5|-1|01,b,a,c,,h,n,,b,{\"0\":\"a\",\"2\":\"b\",\"10\":\"c\",\"x\":1,\"1.5\":\"h\",\"-1\":\"n\","
                + "\"01\":\"z\"},own,p,gtrue,,set1,shadow,p,4|5,f,,TypeError,TypeError,r,0,locked,0,69942,1"
                + "9,,,false,0|10|x|1.5|-1|01,m,M,e,4294967294|4294967295|1e+21,30,10,20,40,10,2,u,w,v,"
                + "40,f3fvf0fu,3,2,8,00k,555,5,f3fvf0fuk,496,f3fvf0fukvk,38,one,true,undefined,TypeErro"
                + "r"
        )
    }

    @Test("Array access follows integrity levels and prototype changes", arguments: [false, true])
    func arrays(traced: Bool) throws {
        let context = JSContext()
        if traced { context.enableSourceTracking() }
        let result = try context.evaluate(
            """
            (function () {
              const out = [];
              function push(a, v) { return a.push(v); }
              function set(a, i, v) { a[i] = v; return a[i]; }
              function get(a, i) { return a[i]; }
              const a = []; push(a, 1); push(a, 2); out.push(a.join('') + a.length);
              const failure = (f) => { try { return f(); } catch (e) { return e.name; } };
              const sealed = Object.seal([1]), frozen = Object.freeze([1]);
              out.push(failure(() => push(sealed, 2)) + sealed.length, failure(() => push(frozen, 2)) + frozen.length);
              out.push(set(sealed, 0, 7), set(frozen, 0, 7));
              const fixed = [1]; Object.defineProperty(fixed, 'length', { writable: false });
              out.push(failure(() => push(fixed, 2)) + fixed.length);
              const like = { length: 1, push: Array.prototype.push }; push(like, 'x'); out.push(like[1] + like.length);
              const own = [1]; own.push = (v) => 'own' + v; out.push(push(own, 3));
              const holes = [, 1]; let seen = '';
              Object.defineProperty(Array.prototype, 0, { get() { return 'p'; }, set(v) { seen += v; }, configurable: true });
              try { out.push(get(holes, 0)); const e = []; out.push(push(e, 8) + ':' + seen + ':' + Object.hasOwn(e, 0)); set([], 0, 9); out.push(seen); }
              finally { delete Array.prototype[0]; }
              const e2 = []; out.push(push(e2, 8) + '' + e2[0]);
              const original = Array.prototype.push;
              Array.prototype.push = function (v) { return 'patched' + v; };
              try { out.push(push([], 1)); } finally { Array.prototype.push = original; }
              out.push(push([], 1), get([1], -1), get([1], '0'), get('ab', 1), get([1], 0.5));
              return out.join();
            })()
            """
        )
        #expect(
            result.description == "122,TypeError1,TypeError1,7,1,TypeError1,x2,own3,p,1:8:false,89,18,1,,1,b,"
        )
    }

    @Test("Global reads follow added, redefined and removed properties", arguments: [false, true])
    func globals(traced: Bool) throws {
        let context = JSContext()
        if traced { context.enableSourceTracking() }
        let result = try context.evaluate(
            """
            (function () {
              const out = [];
              const read = () => { try { return shared; } catch (e) { return e.name; } };
              out.push(read()); globalThis.shared = 1; out.push(read(), read()); globalThis.shared = 2; out.push(read());
              Object.defineProperty(globalThis, 'shared', { get() { return 'got'; }, configurable: true }); out.push(read());
              delete globalThis.shared; out.push(read()); globalThis.shared = 3; out.push(read()); delete globalThis.shared;
              return out.join();
            })()
            """
        )
        #expect(result.description == "ReferenceError,1,1,2,got,ReferenceError,3")
    }

    @Test(
        "A function charges its unconditional statements when it starts, and a loop when it repeats",
        arguments: [
            ("function () {}", 1),
            ("() => 1", 2),
            ("function () { ; { let a = 1; a++; } if (this) { var b; b = 1; } else ; return b; }", 5),
            ("function () { var n = 0; while (n < 3) { n++; ; n++; } }", 6),
            ("function () { var n = 0; do n++; while (n < 3); }", 7),
            ("function () { for (var i = 0; i < 3; i++) for (var j = 0; j < 2; j++) ; }", 12),
            ("function () { a: for (let i = 0; i < 3; i++) { for (;;) { continue a; } } }", 7),
            ("function () { for (const x in { a: 1, b: 1, c: 1 }) { if (x > 'a') break; } }", 6),
            ("function () { switch (1) { case 1: 1; 2; } try { 1; } finally { 2; } }", 5),
        ]
    )
    func steps(source: String, expected: Int) throws {
        let context = JSContext(limits: .init(maximumSteps: 1000))
        let function = try context.callback(from: context.evaluate("(\(source))"))
        _ = try context.invoke(function)
        #expect(1000 - context.interpreter.stepsRemaining == expected)
    }

    @Test("Deep recursion throws and leaves the engine usable", arguments: [false, true])
    func depth(traced: Bool) throws {
        let context = JSContext()
        if traced { context.enableSourceTracking() }
        let result = try context.evaluate(
            """
            (function () {
              function down(n) { return n === 0 ? 0 : 1 + down(n - 1); }
              function forever() { return forever() + 1; }
              function viaMap() { return [0].map(viaMap); }
              const name = f => { try { f(); } catch (e) { return e.name; } };
              return [down(20), name(forever), name(viaMap), down(20)].join();
            })()
            """
        )
        #expect(result.description == "20,RangeError,RangeError,20")
    }

    @Test("Stack traces list functions with and without direct eval, and callbacks, in call order")
    func mixedFrames() throws {
        let context = JSContext()
        context.enableSourceTracking()
        let result = try context.evaluate(
            """
            function names(stack) { return stack.split("\\n").slice(1).map(l => (l.match(/at (\\w+) \\(/) || [])[1]).filter(Boolean).join(">"); }
            function leaf() { return new Error("e").stack; }
            function middle() { eval(""); return leaf(); }
            function top() { return middle(); }
            function thrower() { null.x; }
            function passes() { eval(""); return thrower(); }
            function catcher() { try { passes(); } catch (e) { return names(e.stack); } }
            function after() { catcher(); return names(leaf()); }
            function mapped() { return [0].map(function each() { return names(leaf()); })[0]; }
            [names(top()), catcher(), after(), mapped()].join();
            """,
            sourceName: "example.js"
        )
        #expect(result.description == "leaf>middle>top,thrower>passes>catcher,leaf>after,leaf>each>mapped")
    }
}
