import Testing

@testable import JavaScript

@Suite("ECMAScript language semantics")
struct LanguageSemanticsTests {
    private func value(_ source: String) throws -> String {
        try JSContext().evaluate(source).description
    }

    @Test("constructors, prototypes, this and instanceof")
    func objectModel() throws {
        #expect(
            try value(
                """
                function Point(x) { this.x = x; }
                Point.prototype.double = function () { return this.x * 2; };
                var point = new Point(21);
                [point.double(), point instanceof Point, point.constructor === Point,
                 Object.getPrototypeOf(point) === Point.prototype].join()
                """) == "42,true,true,true")
        #expect(
            try value("var o = { get a() { return 7; }, set a(v) { this.b = v; } }; o.a = 3; o.a + o.b")
                == "10")
        #expect(
            try value("Object.prototype.toString.call([]) + Object.prototype.toString.call(null)")
                == "[object Array][object Null]")
    }

    @Test("try, catch and finally observe thrown values and engine errors")
    func exceptions() throws {
        #expect(
            try value("var log = ''; try { throw 1; } catch (e) { log += e; } finally { log += 'f'; } log")
                == "1f")
        #expect(
            try value("try { missing; } catch (e) { e instanceof ReferenceError && e.name; }")
                == "ReferenceError")
        #expect(try value("try { null.x; } catch (e) { e.constructor === TypeError; }") == "true")
        #expect(try value("function f() { try { return 1; } finally { return 2; } } f()") == "2")
        #expect(throws: JSError.type("boom")) { try JSContext().evaluate("throw new TypeError('boom')") }
        #expect(throws: JSError.host("uncaught JavaScript throw: 5")) { try JSContext().evaluate("throw 5") }
    }

    @Test("strict mode changes assignment, this and early errors")
    func strictMode() throws {
        #expect(try value("undeclared = 1; undeclared") == "1")
        #expect(throws: JSError.self) { try JSContext().evaluate("'use strict'; undeclared = 1;") }
        #expect(try value("function f() { return this === undefined; } f()") == "false")
        #expect(try value("function f() { 'use strict'; return this === undefined; } f()") == "true")
        #expect(try value("010") == "8")
        for source in [
            "'use strict'; 010", "'use strict'; with ({}) {}", "'use strict'; var eval;",
            "'use strict'; delete x;", "function f(a, a) { 'use strict'; }", "'use strict'; var public;",
        ] {
            #expect(throws: JSError.self, "\(source)") { try JSContext().evaluate(source) }
        }
        #expect(try value("var frozen = Object.freeze({ a: 1 }); frozen.a = 2; frozen.a") == "1")
        #expect(throws: JSError.self) {
            try JSContext().evaluate("'use strict'; var frozen = Object.freeze({ a: 1 }); frozen.a = 2;")
        }
    }

    @Test("hoisting, block scope and the temporal dead zone")
    func declarations() throws {
        #expect(
            try value("var seen = typeof later + typeof hoisted; var later = 1; function hoisted() {} seen")
                == "undefinedfunction")
        #expect(try value("let a = 1; { let a = 2; } a") == "1")
        #expect(throws: JSError.self) { try JSContext().evaluate("{ early; let early = 1; }") }
        #expect(throws: JSError.self) { try JSContext().evaluate("const fixed = 1; fixed = 2;") }
        #expect(throws: JSError.self) { try JSContext().evaluate("let twice; let twice;") }
        #expect(
            try value(
                "var fs = []; for (let i = 0; i < 3; i++) fs.push(function () { return i; }); fs[0]() + fs[2]()"
            )
                == "2")
    }

    @Test("switch, labels, do-while, for-in, with and the comma operator")
    func statements() throws {
        #expect(
            try value(
                "var r = ''; switch (2) { case 1: r += 'a'; case 2: r += 'b'; case 3: r += 'c'; break; default: r += 'd'; } r"
            )
                == "bc")
        #expect(
            try value(
                "var n = 0; outer: for (var i = 0; i < 3; i++) { for (var j = 0; j < 3; j++) { if (j === 1) continue outer; n++; } } n"
            )
                == "3")
        #expect(try value("var i = 0; do { i++; } while (i < 5); i") == "5")
        #expect(
            try value("var keys = []; for (var k in { b: 1, a: 2, 1: 3 }) keys.push(k); keys.join()")
                == "1,b,a")
        #expect(try value("var o = { x: 4 }; with (o) { x = 5; } o.x") == "5")
        #expect(try value("(1, 2, 3)") == "3")
        #expect(throws: JSError.self) { try JSContext().evaluate("break;") }
        #expect(throws: JSError.self) { try JSContext().evaluate("var a = 1 var b = 2") }
        #expect(try value("var a = 1\nvar b = 2\na + b") == "3")
    }

    @Test("let declarations, labelled functions and logical assignment targets depend on position")
    func statementPositions() throws {
        #expect(try value("'use strict'; let a = 1; { let a = 2; } a") == "1")
        #expect(try value("var let = 1; if (true) let\n{ let = 2; }\nlet") == "2")
        #expect(try value("label: function declared() { return 3; } declared()") == "3")
        for source in [
            "if (true) let x = 1;", "while (false) let [a] = [];", "if (true) label: function f() {}",
            "with ({}) function f() {}", "while (false) function f() {}",
            "'use strict'; label: function f() {}", "f() &&= 1;", "f() ??= 1;",
        ] {
            #expect(throws: JSError.self, "\(source)") { try JSContext().evaluate(source) }
        }
        // A call is a web-compatible assignment target in sloppy code: it fails when it runs.
        #expect(
            try value(
                "var ran = false; function f() { ran = true; } try { f() = 1; } catch (e) { ran && e.name; }")
                == "ReferenceError")
    }

    @Test("conversions follow ToPrimitive, ToNumber and Number::toString")
    func conversions() throws {
        #expect(try value("({ valueOf: function () { return 2; } }) * 3") == "6")
        #expect(try value("[1, [2, 3]] + ''") == "1,2,3")
        #expect(try value("'b' > 'a'") == "true")
        #expect(
            try value("[0.1 + 0.2, 1e21, 1e-7, 123456789012345680000, -0, 0.000001].join(' ')")
                == "0.30000000000000004 1e+21 1e-7 123456789012345680000 0 0.000001")
        #expect(
            try value("[+'0x10', +' 12 ', +'1e3', +'', +'1_0', +'Infinity'].join()")
                == "16,12,1000,0,NaN,Infinity")
        #expect(
            try value("(255).toString(16) + (0.5).toString(2) + parseInt('ff', 16) + parseFloat('3.5px')")
                == "ff0.12553.5")
        // Digit formatting rounds the exact binary value, and a tie goes up.
        #expect(
            try value(
                """
                [(0.5).toFixed(0), (2.5).toFixed(0), (1.005).toFixed(2), (-0.0000001).toFixed(2),
                 (9.99).toFixed(1), (1e20).toFixed(1), (123.456).toExponential(2), (0).toExponential(),
                 (1e21).toPrecision(3), (0.000123).toPrecision(2), (123456).toPrecision(2),
                 (99.99).toPrecision(3), Math.imul(0xffffffff, 5), Math.clz32(1), Math.fround(5.5),
                 Math.hypot(3, 4)].join(' ')
                """)
                == "1 3 1.00 -0.00 10.0 100000000000000000000.0 1.23e+2 0e+0 1.00e+21 0.00012 1.2e+5 100 -5 31 5.5 5"
        )
        #expect(
            try value(
                """
                [encodeURIComponent('a b&c/\\u00e9'), encodeURI('a b&c/\\u00e9'), decodeURIComponent('%E2%82%AC%26'),
                 decodeURI('%E2%82%AC%26')].join(' ')
                """) == "a%20b%26c%2F%C3%A9 a%20b&c/%C3%A9 \u{20AC}& \u{20AC}%26")
        #expect(try value("try { decodeURIComponent('%C0%80'); } catch (e) { e.name; }") == "URIError")
        #expect(try value("null == undefined && null !== undefined && NaN !== NaN && '1' == 1") == "true")
    }

    @Test("arguments mirror parameters in non-strict functions only")
    func argumentsObject() throws {
        #expect(
            try value(
                "function f(a, b) { a = 5; arguments[1] = 6; return [arguments[0], b].join(); } f(1, 2)")
                == "5,6")
        #expect(
            try value(
                """
                function f(a) {
                  Object.defineProperty(arguments, '0', { writable: false });
                  a = 9;
                  return arguments[0];
                }
                f(1)
                """) == "1")
        #expect(try value("function f(a) { delete arguments[0]; arguments[0] = 4; return a; } f(1)") == "1")
        #expect(try value("function f(a) { arguments[0] = 2; return a; } f()") == "undefined")
        #expect(
            try value(
                "function f(a) { 'use strict'; a = 5; arguments[0] = 7; return a + ',' + arguments[0]; } f(1)"
            )
                == "5,7")
        #expect(throws: JSError.self) {
            try JSContext().evaluate("(function () { 'use strict'; return arguments.callee; })()")
        }
        #expect(throws: JSError.self) { try JSContext().evaluate("(function () {}).caller") }
    }

    @Test("symbols are unique property keys with well-known protocol hooks")
    func symbols() throws {
        #expect(
            try value(
                """
                var key = Symbol('k'), o = { [key]: 1, plain: 2 };
                [typeof key, o[key], Object.keys(o).length, Object.getOwnPropertySymbols(o)[0] === key,
                 key.toString(), key.description, Symbol.for('a') === Symbol.for('a'),
                 Symbol('a') === Symbol('a')].join()
                """) == "symbol,1,1,true,Symbol(k),k,true,false")
        #expect(
            try value("var o = { [Symbol.toPrimitive]: function (hint) { return hint; } }; `${o}` + (o + '')")
                == "stringdefault")
        #expect(
            try value(
                "var Even = { [Symbol.hasInstance]: function (n) { return n % 2 === 0; } }; 4 instanceof Even"
            )
                == "true")
        #expect(
            try value("Object.prototype.toString.call({ [Symbol.toStringTag]: 'Tagged' })")
                == "[object Tagged]")
        #expect(throws: JSError.self) { try JSContext().evaluate("Symbol() + ''") }
        #expect(throws: JSError.self) { try JSContext().evaluate("new Symbol()") }
    }

    @Test("patterns, defaults, rest, spread and for-of use the iteration protocol")
    func patternsAndIteration() throws {
        #expect(
            try value("var [a, , b = 3, ...rest] = [1, 2, undefined, 4, 5]; [a, b, rest.length].join()")
                == "1,3,2")
        #expect(
            try value(
                "var { x, y: { z = 7 } = {}, ...others } = { x: 1, p: 2, q: 3 }; [x, z, Object.keys(others)].join()"
            )
                == "1,7,p,q")
        #expect(
            try value("var a, b; [a, b] = [1, 2]; [b, a] = [a, b]; ({ a = 9, c: b } = { c: 4 }); a + ',' + b")
                == "9,4")
        #expect(
            try value(
                "function f(a, b = a + 1, ...more) { return [a, b, more.length, f.length].join(); } f(1) + '|' + f(1, 2, 3, 4)"
            )
                == "1,2,0,1|1,2,2,1")
        #expect(try value("function f({ a }, [b]) { return a + b; } f({ a: 1 }, [2])") == "3")
        #expect(try value("Math.max(...[1, 5, 3], ...'42') + [...'ab', ...[1]].join('')") == "5ab1")
        #expect(try value("var o = { ...{ a: 1, b: 2 }, b: 3 }; o.a + o.b") == "4")
        #expect(
            try value("var total = 0; for (var [k, v] of [[1, 2], [3, 4]]) total += k * v; total") == "14")
        #expect(try value("var out = ''; for (const c of 'a\u{1F600}b') out += c.length; out") == "121")
        #expect(
            try value(
                """
                var closed = 0, it = { [Symbol.iterator]() { return {
                  next() { return { value: 1, done: false }; }, return() { closed++; return {}; } }; } };
                for (var v of it) break;
                var [first] = it;
                closed
                """) == "2")
        #expect(try value("try { var [q] = null; } catch (e) { e.name; }") == "TypeError")
        #expect(try value("try { (function (a = b, b) {})(); } catch (e) { e.name; }") == "ReferenceError")
        #expect(throws: JSError.self) { try JSContext().evaluate("({ a = 1 })") }
        #expect(throws: JSError.self) { try JSContext().evaluate("function f(a = 1) { 'use strict'; }") }
    }

    @Test("classes, super and new.target")
    func classes() throws {
        #expect(
            try value(
                """
                class Animal {
                  constructor(name) { this.name = name; }
                  speak() { return this.name + ' makes a sound'; }
                  static create(name) { return new this(name); }
                  get upper() { return this.name.toUpperCase(); }
                }
                class Dog extends Animal {
                  constructor(name) { super(name); this.kind = new.target.name; }
                  speak() { return super.speak() + ', woof'; }
                }
                var d = Dog.create('Rex');
                [d.speak(), d.kind, d.upper, d instanceof Animal, typeof Dog, Dog.name, Dog.length,
                 Object.keys(Dog.prototype).length, Object.getPrototypeOf(Dog) === Animal].join('|')
                """) == "Rex makes a sound, woof|Dog|REX|true|function|Dog|1|0|true")
        #expect(
            try value(
                "class A extends Array {} var a = new A(); a.push(1, 2); a.length + ',' + (a instanceof A)")
                == "2,true")
        #expect(
            try value(
                "class E extends Error {} try { throw new E('m'); } catch (e) { (e instanceof E) + e.message; }"
            ) == "truem")
        #expect(
            try value("var o = { __proto__: { f() { return 1; } }, f() { return super.f() + 1; } }; o.f()")
                == "2")
        #expect(try value("try { class A {} A(); } catch (e) { e.name; }") == "TypeError")
        #expect(
            try value(
                "class A {} class B extends A { constructor() { this.x = 1; } } try { new B(); } catch (e) { e.name; }"
            )
                == "ReferenceError")
        #expect(try value("try { C; class C {} } catch (e) { e.name; }") == "ReferenceError")
        #expect(
            try value("function F() { return new.target === F; } [new F() instanceof F, F()].join()")
                == "true,false")
        #expect(throws: JSError.self) { try JSContext().evaluate("function f() { super.x; }") }
        #expect(throws: JSError.self) {
            try JSContext().evaluate("class A { constructor() {} constructor() {} }")
        }
    }

    @Test("Date keeps a clipped time value and converts it to calendar fields and strings")
    func dates() throws {
        #expect(
            try value(
                """
                var leap = new Date(Date.UTC(2020, 1, 29, 12, 30, 45, 123));
                var rolled = new Date(2001, 0, 31);
                rolled.setMonth(1);
                [leap.toISOString(), leap.getUTCDay(), Date.parse('1970-01-02T00:00:00Z'),
                 new Date(0).toUTCString(), rolled.getMonth() + ':' + rolled.getDate(),
                 Date.parse(new Date(1e12).toString()), Date.parse(new Date(-1e12).toUTCString()),
                 new Date(8.64e15 + 1).getTime(), new Date(1999, 11).getFullYear(), new Date(99, 0).getFullYear(),
                 JSON.stringify({ at: new Date(0) }), typeof (new Date(0) + 1), new Date(5) - 2,
                 Object.prototype.toString.call(new Date(0)), String(new Date(NaN))].join('|')
                """)
                == "2020-02-29T12:30:45.123Z|6|86400000|Thu, 01 Jan 1970 00:00:00 GMT|2:3|1000000000000"
                + "|-1000000000000|NaN|1999|1999|{\"at\":\"1970-01-01T00:00:00.000Z\"}|string|3"
                + "|[object Date]|Invalid Date")
        #expect(try value("try { new Date(NaN).toISOString(); } catch (e) { e.name; }") == "RangeError")
        #expect(try value("try { Date.prototype.getTime.call({}); } catch (e) { e.name; }") == "TypeError")
    }

    @Test("regular expressions match by backtracking and drive the string pattern methods")
    func regularExpressions() throws {
        #expect(
            try value(
                #"""
                var date = /(?<year>\d{4})-(?<month>\d\d)/u.exec('on 2024-05-17');
                var sticky = /o/y;
                sticky.lastIndex = 1;
                [date.index, date[1], date.groups.month, /^a.+?c$/m.test('x\nabbc'), 'aBc'.replace(/b/i, '[$&]'),
                 'a1b22c'.split(/\d+/).join(), 'x-y_z'.replace(/[-_](\w)/g, function (all, c) { return c.toUpperCase(); }),
                 /(a)|(b)/.exec('b')[1], /(?<=\$)\d+(?!\d)/.exec('cost $42')[0], /(.)\1/.exec('hello')[0],
                 'aaa'.lastIndexOf('a'), sticky.test('foo'), sticky.lastIndex, /\u{1F600}/u.test('\u{1F600}'),
                 'a,b'.match(/[^,]+/g).length, String(/a\/b/), /[\q{ab}c]/v.exec('xab')[0],
                 [...'a1b2'.matchAll(/\d/g)].map(function (m) { return m[0]; }).join(''),
                 /(?:a|ab)(?:c|bcd)(?:d*)/.exec('abcd')[0], /(a*)*/.exec('b')[1], /\p{Lu}+/u.exec('abCDe')[0]].join('|')
                """#)
                == "3|2024|05|true|a[B]c|a,b,c|xYZ||42|ll|2|true|2|true|2|/a\\/b/|ab|12|abcd||CD")
        for source in [
            "/(/", "/a**/", "/\\1/u", "/[b-a]/", "/(?<n>a)(?<n>b)/", "/a/gg", "/{1}/u", "new RegExp('[')",
        ] {
            #expect(throws: JSError.self) { try JSContext().evaluate(source) }
        }
        // A pattern that needs exponential backtracking ends in the step limit.
        #expect(throws: JSError.self) {
            try JSContext(limits: JSExecutionLimits(maximumSteps: 10_000)).evaluate(
                "/^(a+)+$/.test('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab')")
        }
        #expect(
            try value(#"/(𐐀)\1/iu.test('𐐀𐐨') && /(𐐀)\1/iv.test('𐐀𐐨')"#) == "true")
        #expect(try value(#"/(?<=\1(𐐀))x/iu.test('𐐀𐐨x') && !/(?<=\1(𐐀))x/iu.test('b𐐨x')"#) == "true")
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

    @Test("class fields, private names and static blocks")
    func classElements() throws {
        #expect(
            try value(
                """
                var order = [];
                class Counter {
                  #count = (order.push('field'), 1);
                  step = 2;
                  static #made = 0;
                  static label;
                  static { order.push('static'); Counter.label = 'c'; }
                  constructor() { order.push('constructor'); Counter.#made++; }
                  #bump() { return this.#count += this.step; }
                  get #twice() { return this.#count * 2; }
                  next() { return [this.#bump(), this.#twice].join(':'); }
                  static made() { return Counter.#made; }
                  static owns(value) { return #count in value; }
                }
                class Child extends Counter { extra = this.step + 1; }
                var c = new Child();
                [c.next(), Counter.made(), Counter.owns(c), Counter.owns({}), Counter.label, c.extra,
                 Object.keys(c).join(), order.join()].join('|')
                """) == "3:6|1|true|false|c|3|step,extra|static,field,constructor")
        #expect(
            try value(
                "class A { #x = 1; static read(o) { return o.#x; } } try { A.read({}); } catch (e) { e.name; }"
            ) == "TypeError")
        #expect(
            try value(
                "class A { #m() {} static write(o) { o.#m = 1; } } try { A.write(new A()); } catch (e) { e.name; }"
            ) == "TypeError")
        #expect(try value("#!ignored first line\n1 + 1") == "2")
        for source in [
            "class A { m() { return this.#missing; } }", "class A { #x; #x; }",
            "class A { #x; m() { delete this.#x; } }", "class A { x = arguments; }",
            "class A { static { return; } }", "class A { constructor; }", "var o = {}; o.#x;",
        ] {
            #expect(throws: JSError.self) { try JSContext().evaluate(source) }
        }
    }

    @Test("tagged templates, Reflect and JSON")
    func templatesReflectAndJSON() throws {
        #expect(
            try value(
                """
                function tag(strings, a, b) { return strings.raw.join('|') + a + b + Object.isFrozen(strings); }
                function site() { return (function (s) { return s; })`x`; }
                tag`a\\n${1}b${2}` + (site() === site())
                """) == "a\\n|b|12truetrue")
        #expect(
            try value("(function (s) { return s[0] === undefined && s.raw[0]; })`\\unicode`") == "\\unicode")
        #expect(
            try value(
                """
                var o = {};
                [Reflect.defineProperty(o, 'a', { value: 1 }), Reflect.set(o, 'a', 2), Reflect.has(o, 'a'),
                 Reflect.ownKeys(o).length, Reflect.apply(Math.max, null, [1, 3]),
                 Reflect.construct(function () { this.t = new.target; }, [], Array).t === Array].join()
                """) == "true,false,true,1,3,true")
        #expect(
            try value(
                """
                JSON.stringify({ a: [1, 'x', null, undefined, function () {}], b: { toJSON() { return 2; } },
                  c: undefined, 'd"': NaN })
                """) == #"{"a":[1,"x",null,null,null],"b":2,"d\"":null}"#)
        #expect(try value("JSON.stringify([1, { a: 2 }], null, 1)") == "[\n 1,\n {\n  \"a\": 2\n }\n]")
        #expect(
            try value(#"var v = JSON.parse('{"a":[1,2,{"b":"\\u0041\\n"}],"c":-1.5e2}'); v.a[2].b + v.c"#)
                == "A\n-150")
        #expect(
            try value(
                #"JSON.parse('[1,2,3]', function (k, v) { return typeof v === 'number' ? v * 2 : v; }).join()"#
            )
                == "2,4,6")
        #expect(try value("try { JSON.parse('{a:1}'); } catch (e) { e.name; }") == "SyntaxError")
        #expect(
            try value("var o = {}; o.o = o; try { JSON.stringify(o); } catch (e) { e.name; }") == "TypeError")
    }

    @Test("array methods build their result through the species constructor and the iteration protocol")
    func arrayConstructionAndSpecies() throws {
        #expect(
            try value(
                #"""
                class Stack extends Array {}
                var stack = Stack.from(new Set([3, 1, 2]), function (n) { return n * 2; });
                var plain = function () {};
                plain.prototype = Array.prototype;
                var spread = { length: 2, 0: 'a', 1: 'b' };
                spread[Symbol.isConcatSpreadable] = true;
                var source = [3, 1, 2];
                [stack instanceof Stack, stack.map(String) instanceof Stack, stack.join(), Stack.of(7).length,
                 [1, [2, [3, [4]]]].flat(2).length, [1, 2].flatMap(function (n) { return [n, n]; }).join(''),
                 ['x'].concat(spread, [1]).join(''), [1, 2, 3, 4, 5].copyWithin(1, 0, 3).join(''),
                 source.toSorted().join('') + source.join(''), source.with(-1, 9).join(''),
                 [1, 2, 3].findLast(function (n) { return n < 3; }), new Array(3).fill(0).at(-1),
                 Object.keys(Object.groupBy([1, 2, 3], function (n) { return n % 2 ? 'odd' : 'even'; })).join(),
                 Object.fromEntries([['a', 1]]).a].join('|')
                """#) == "true|true|6,2,4|1|4|1122|xab1|11235|123312|319|2|0|odd,even|1")
    }

    @Test("a proxy routes object operations through its traps and keeps the target's invariants")
    func proxyTraps() throws {
        #expect(
            try value(
                #"""
                var log = [];
                var target = { kept: 1 };
                Object.defineProperty(target, 'fixed', { value: 7 });
                var proxy = new Proxy(target, {
                    get: function (t, key, receiver) { log.push('get ' + String(key)); return key === 'fixed' ? 8 : t[key]; },
                    has: function (t, key) { log.push('has ' + key); return key in t; },
                    ownKeys: function () { return ['kept', 'fixed']; },
                    deleteProperty: function (t, key) { log.push('delete ' + key); return delete t[key]; }
                });
                var child = Object.create(proxy);
                var doubled = new Proxy(function (n) { return n; }, {
                    apply: function (f, self, list) { return f(list[0]) * 2; },
                    construct: function (f, list) { return { made: list[0] }; }
                });
                var revocable = Proxy.revocable({}, {});
                revocable.revoke();
                function thrown(body) { try { body(); return 'none'; } catch (error) { return error.name; } }
                [child.kept, 'kept' in proxy, delete proxy.kept, Object.keys(proxy).join(), log.join(),
                 thrown(function () { proxy.fixed; }), doubled(4), new doubled(5).made, typeof doubled,
                 Array.isArray(new Proxy([], {})), thrown(function () { revocable.proxy.x; }),
                 thrown(function () { Object.keys(new Proxy({ a: 1 }, { ownKeys: function () { return [1]; } })); })
                ].join('|')
                """#)
                == "1|true|true||get kept,has kept,delete kept|TypeError|8|5|function|true|TypeError|TypeError"
        )
    }

    @Test("Map, Set and their weak counterparts keep insertion order and SameValueZero keys")
    func keyedCollections() throws {
        #expect(
            try value(
                #"""
                const groups = Map.groupBy(['\u00e9', 'e\u0301', -0, +0, NaN, NaN], item => item);
                [groups.size, groups.get('e\u0301').length, groups.get(0).length, groups.get(NaN).length].join()
                """#) == "4,1,2,2")
        #expect(
            try value(
                """
                var m = new Map([['a', 1], [NaN, 2]]); m.set(-0, 3).set('a', 4); m.delete(NaN);
                var s = new Set([1, 1, '1', 2]);
                var seen = []; for (var [k, v] of m) seen.push(k + '=' + v);
                [m.size, m.get(0), seen.join(';'), s.size, [...s].join(''), s.has('1')].join()
                """) == "2,3,a=4;0=3,3,112,true")
        #expect(
            try value(
                "var s = new Set([1, 2]), out = []; for (var v of s) { out.push(v); if (v === 1) s.add(3); } out.join()"
            )
                == "1,2,3")
        #expect(
            try value(
                "var k = {}, w = new WeakMap([[k, 1]]), ws = new WeakSet([k]); [w.get(k), w.has({}), ws.has(k)].join()"
            )
                == "1,false,true")
        #expect(try value("try { new WeakMap().set(1, 1); } catch (e) { e.name; }") == "TypeError")
        #expect(try value("try { Map(); } catch (e) { e.name; }") == "TypeError")
    }

    @Test("eval and the Function constructor")
    func dynamicCode() throws {
        #expect(try value("var x = 1; function f() { var x = 2; return eval('x'); } f()") == "2")
        #expect(try value("var x = 1; function f() { var x = 2; return (0, eval)('x'); } f()") == "1")
        #expect(try value("new Function('a', 'b', 'return a + b')(2, 3)") == "5")
        #expect(try value("try { eval('var = 1'); } catch (e) { e instanceof SyntaxError; }") == "true")
        // Declarations made by non-strict eval are deletable and must not shadow a lexical binding.
        #expect(try value("function f() { eval('var v = 1'); return delete v; } f()") == "true")
        #expect(try value("function f() { var v = 1; return delete v; } f()") == "false")
        #expect(
            try value("function f() { let v; { try { eval('var v'); } catch (e) { return e.name; } } } f()")
                == "SyntaxError")
        #expect(try value("try { throw 1; } catch (e) { eval('var e = 2'); e; }") == "2")
        #expect(
            try value(
                """
                Object.defineProperty(this, 'fixed', { value: 1, writable: false, configurable: false });
                try { (0, eval)('function fixed() {}'); } catch (e) { e.name; }
                """) == "TypeError")
        #expect(try value("try { for (let k in { k }) {} } catch (e) { e.name; }") == "ReferenceError")
        #expect(
            try value(
                "var named; (named) = function () {}; var plain = function () {}; named.name + plain.name")
                == "plain")
    }

    @Test("property attributes and integrity levels")
    func attributes() throws {
        #expect(
            try value(
                "var o = {}; Object.defineProperty(o, 'a', { value: 1 }); o.a = 2; delete o.a; o.a + Object.keys(o).length"
            )
                == "1")
        #expect(throws: JSError.self) {
            try JSContext().evaluate(
                "var o = {}; Object.defineProperty(o, 'a', { value: 1 }); Object.defineProperty(o, 'a', { value: 2 });"
            )
        }
        #expect(
            try value("var a = [1, 2, 3]; a.length = 1; a[3] = 9; a.length + ':' + a.join()") == "4:1,,,9")
        #expect(
            try value(
                "var d = Object.getOwnPropertyDescriptor([], 'length'); [d.writable, d.enumerable, d.configurable].join()"
            )
                == "true,false,false")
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
                "function f(n) { return n ? f(n - 1) : 0; } try { f(1000); } catch (e) { e instanceof RangeError; }"
            )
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
