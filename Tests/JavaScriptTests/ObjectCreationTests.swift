import Foundation
import Testing

@testable import JavaScript

@Suite("Creating objects with all of their properties")
struct ObjectCreationTests {
    /// A context with a function `disturb`, which frees unused shapes and unreachable objects.
    private func context() -> JSContext {
        let context = JSContext()
        let disturb = JSNativeFunction(hostFunction: "disturb", length: 0) { [unowned context] _ in
            let interpreter = context.interpreter
            interpreter.realm.collectCycles(in: interpreter, cache: nil)
            interpreter.realm.shapes.prune()
            return .number(0)
        }
        context.setGlobal("disturb", value: .object(disturb))
        return context
    }

    @Test("a literal that throws releases the values it has, and the next one is complete")
    func throwingLiteral() throws {
        let context = JSContext()
        _ = try context.evaluate(
            """
            function make(first, fail) {
                return { first, second: [first], third: fail ? null.x : 3, fourth: 4 };
            }
            make(1, false);
            """
        )
        weak var held: JSObject?
        do {
            let object = context.makeHostObject(prototype: context.interpreter.objectPrototype)
            held = object
            context.setGlobal("held", value: .object(object))
        }
        _ = try context.evaluate("try { make(held, true); } catch {} held = null;")
        context.collectCycles()
        #expect(held == nil)
        #expect(
            try context.evaluate("JSON.stringify(make(1, false))").description
                == #"{"first":1,"second":[1],"third":3,"fourth":4}"#
        )
    }

    @Test("the values of a literal can create objects from the same literal")
    func recursiveLiteral() throws {
        let result = try JSContext().evaluate(
            """
            const make = (n) => ({ n, child: n > 0 ? make(n - 1) : null, after: -n });
            JSON.stringify([make(2), make(0)]);
            """
        )
        let none = #"{"n":0,"child":null,"after":0}"#
        #expect(
            result.description
                == #"[{"n":2,"child":{"n":1,"child":\#(none),"after":-1},"after":-2},\#(none)]"#
        )
    }

    @Test("the values of a literal survive a cycle pass and freed shapes")
    func disturbedLiteral() throws {
        let result = try context().evaluate(
            """
            const make = (i) => ({ first: { i }, ['x']: 0, second: disturb() });
            const plain = (i) => ({ first: { i }, second: disturb(), third: [i, disturb()] });
            const out = [];
            for (let i = 0; i < 4; i++) {
                const object = plain(i);
                out.push(object.first.i, object.second, object.third.join('-'), make(i).first.i);
            }
            out.join();
            """
        )
        #expect(result.description == "0,0,0-0,0,1,0,1-0,1,2,0,2-0,2,3,0,3-0,3")
    }

    @Test(
        "a literal defines its properties in order, whatever they are",
        arguments: [
            ("({ a: 1, b: 2, a: 3 })", #"{"a":3,"b":2}2"#),
            ("({ a: 1, __proto__: { b: 2 } })", #"{"a":1}2"#),
            ("({ b: 1, __proto__() {} })", #"{"b":1}1own"#),
            ("(() => { const __proto__ = 5; return { b: 1, __proto__ }; })()", #"{"b":1,"__proto__":5}1own"#),
            ("({ b: 1, get a() { return this.b; }, c: 3 })", #"{"b":1,"a":1,"c":3}1"#),
            ("({ b: 1, ...{ d: 1, b: 2 }, c: 3 })", #"{"b":2,"d":1,"c":3}2"#),
            ("({ b: 1, 2: 'two', 1: 'one' })", #"{"1":"one","2":"two","b":1}1"#),
            ("({ ['a' + 1]: 1, b: 1 })", #"{"a1":1,"b":1}1"#),
            ("({})", "{}"),
        ]
    )
    func literalForms(literal: String, expected: String) throws {
        let result = try JSContext().evaluate(
            """
            const make = () => \(literal);
            const out = [];
            for (let i = 0; i < 3; i++) {
                const object = make();
                out.push(
                    JSON.stringify(object) + (object.b ?? '')
                        + (Object.hasOwn(object, '__proto__') ? 'own' : '')
                );
            }
            out.join('|');
            """
        )
        #expect(result.description == "\(expected)|\(expected)|\(expected)")
    }

    @Test(
        "an object whose methods do not use `super` is freed without a cycle pass",
        arguments: [
            "({ method() { return this; } })",
            "({ get value() { return 1; }, set value(value) {} })",
            "({ ['meth' + 'od']() { return new Date(0); } })",
            "({ async *method() { yield () => this; } })",
            "(() => { const object = { method() { return 1; } }; object.method(); return object; })()",
        ]
    )
    func methodsWithoutHomeObject(literal: String) throws {
        let context = JSContext()
        weak var tracked: JSObject?
        let track = JSNativeFunction(hostFunction: "track", length: 1) { arguments in
            guard case .object(let object) = arguments.first else { return .boolean(false) }
            tracked = object
            return .boolean(true)
        }
        context.setGlobal("track", value: .object(track))
        #expect(try context.evaluate("(() => track(\(literal)))()").description == "true")
        #expect(tracked == nil)
    }

    @Test("`super` finds its home object from every place in a method that can use it")
    func superPlaces() throws {
        let result = try JSContext().evaluate(
            """
            class Base {
                static name() { return 'S'; }
                name() { return 'B'; }
            }
            const parent = { name() { return 'P'; } };
            const literal = {
                __proto__: parent,
                direct() { return super.name(); },
                arrow() { return (() => () => super.name())()(); },
                parameter(value = super.name()) { return value; },
                evaluated() { return eval('(() => super.name())()'); },
                nested() { return { __proto__: { name: () => 'N' }, m() { return super.name(); } }.m(); },
                key() { return Object.keys({ [super.name()]() {} })[0]; },
                get getter() { return super.name(); },
                *generator() { yield super.name(); },
            };
            class Derived extends Base {
                field = super.name();
                lazy = () => super.name();
                static field = super.name();
                static { this.block = super.name(); }
                constructor() { super(); this.own = super.name(); }
            }
            const made = new Derived();
            [
                literal.direct(), literal.arrow(), literal.parameter(), literal.evaluated(), literal.nested(),
                literal.key(), literal.getter, literal.generator().next().value,
                made.field, made.lazy(), Derived.field, Derived.block, made.own,
            ].join('');
            """
        )
        #expect(result.description == "PPPPNPPPBBSSB")
    }

    @Test(
        "a copy made by a spread has the enumerable properties of its source as plain data",
        arguments: [
            ("{ b: 1, a: { c: 2 } }", "b,a"),
            ("{ b: 1, 2: 0, 1: 0, [symbol]: 3 }", "1,2,b,Symbol(s)"),
            ("Object.create({ inherited: 1 }, { own: { value: 1, enumerable: true }, hidden: {} })", "own"),
            ("Object.freeze({ b: 1, a: 2 })", "b,a"),
            ("{ b: 1, get a() { return 2; } }", "b,a"),
            ("(() => { const o = { a: 1, b: 2, c: 3 }; delete o.a; return o; })()", "b,c"),
            ("new Proxy({ b: 1, a: 2 }, {})", "b,a"),
            ("new (class { b = 1; #a = 2; })", "b"),
            ("['x', 'y']", "0,1"),
            ("'xy'", "0,1"),
            ("null", ""),
        ]
    )
    func spreadCopies(source: String, keys: String) throws {
        let result = try JSContext().evaluate(
            """
            const symbol = Symbol('s'), source = \(source), before = Reflect.ownKeys(Object(source ?? {})).length;
            const copy = { ...source }, more = { ...source, last: 1 };
            const plain = Object.values(Object.getOwnPropertyDescriptors(copy)).every(
                (property) => property.writable && property.enumerable && property.configurable
            );
            const names = Reflect.ownKeys(copy);
            const equal = names.every((key) => copy[key] === source[key] && more[key] === source[key]);
            for (const key of names) copy[key] = 'changed';
            copy.added = 1;
            const kept = names.every((key) => source[key] !== 'changed')
                && Reflect.ownKeys(Object(source ?? {})).length === before;
            [names.map(String).join(), plain, equal, kept, more.last, Object.isExtensible(copy)].join('|');
            """
        )
        #expect(result.description == "\(keys)|true|true|true|1|true")
    }

    @Test("methods of a literal find the prototype of their object")
    func methods() throws {
        let result = try JSContext().evaluate(
            """
            const make = () => ({ a: 1, toString() { return 'own ' + super.toString(); }, b: function () {} });
            const first = make(), second = make();
            Object.setPrototypeOf(second, { toString: () => 'other' });
            [first, second, first.toString.name, first.b.name].join();
            """
        )
        #expect(result.description == "own [object Object],own other,toString,b")
    }

    @Test("a literal with very many properties is complete")
    func largeLiteral() throws {
        let properties = (0..<200).map { "k\($0): \($0)" }.joined(separator: ", ")
        let result = try JSContext().evaluate(
            """
            const make = () => ({ \(properties) });
            make();
            Object.entries(make()).every(([key, value], index) => key === 'k' + index && value === index);
            """
        )
        #expect(result.description == "true")
    }

    @Test("a function of another realm creates complete objects from its literals")
    func otherRealm() throws {
        let other = context()
        let context = context()
        let source = "globalThis.make = (value) => ({ value, more: [value] }); make(0); make;"
        context.setGlobal("foreign", value: try other.evaluate(source))
        for round in 0..<3 {
            let expected = #"{"value":\#(round),"more":[\#(round)]}"#
            #expect(try context.evaluate("JSON.stringify(foreign(\(round)))").description == expected)
            _ = try context.evaluate("disturb()")
            #expect(try other.evaluate("JSON.stringify(make(\(round)))").description == expected)
            _ = try other.evaluate("disturb()")
        }
    }

    @Test("constructed objects hold what their constructors add, whatever the last object held")
    func constructors() throws {
        let result = try JSContext().evaluate(
            """
            class Base { a = 1; constructor(count) { for (let i = 0; i < count; i++) this['n' + i] = i; } }
            class Derived extends Base { b = 2; constructor(count) { super(count); this.c = 3; } }
            class Default extends Derived { d = 4; }
            function Plain(count) { if (count) { this.x = count; this.y = count; } }
            const size = (object) => Object.keys(object).length;
            const out = [];
            for (const count of [0, 5, 40, 1]) {
                out.push(size(new Base(count)), size(new Derived(count)), size(new Default(count)));
                out.push(size(new Plain(count)), size(Reflect.construct(Base, [count], Plain)));
            }
            out.join();
            """
        )
        #expect(result.description == "1,3,4,0,1,6,8,9,2,6,41,43,44,2,41,2,4,5,2,2")
    }

    @Test("a field initializer can construct an instance of its own class between constant fields")
    func recursiveFields() throws {
        let result = try JSContext().evaluate(
            """
            let depth = 0;
            class Node {
                a = 1; b = 'b';
                child = depth++ < 2 ? new Node() : null;
                c = 3; #d = 4;
                d() { return this.#d; }
            }
            const out = [];
            for (let i = 0; i < 2; i++) {
                depth = 0;
                const node = new Node();
                out.push(Object.keys(node).join(''), node.child.child.c, node.child.child.child, node.child.d());
            }
            out.join();
            """
        )
        #expect(result.description == "abchildc,3,,4,abchildc,3,,4")
    }

    @Test(
        "a small object does not keep the room that a larger one of its constructor used",
        arguments: [
            "function (count) { add(this, count); }",
            "class { constructor(count) { add(this, count); } }",
            "class extends Base {}",
            "class extends Base { constructor(count) { super(count); } }",
            "function (count) { this.x = this.y = 0; delete this.x; delete this.y; add(this, count); }",
        ]
    )
    func roomOfSmallInstances(constructor: String) throws {
        let additions = (0..<40).map { "if (count > \($0)) object.n\($0) = \($0);" }.joined(separator: " ")
        let context = JSContext()
        let small = try context.evaluate(
            """
            function add(object, count) { \(additions) }
            class Base { constructor(count) { add(this, count); } }
            const Make = \(constructor), large = new Make(40), small = new Make(1);
            small;
            """
        )
        guard case .object(let small) = small else {
            Issue.record("the constructor makes no object")
            return
        }
        #expect(JSSlotBuffer.capacity(of: small.slotClass) <= 4)
        let result = try context.evaluate(
            """
            small.a = 'a'; small.b = 'b'; small.c = 'c'; small.d = 'd';
            Object.values(small).join() + '|' + Object.values(large).join();
            """
        )
        #expect(result.description == "0,a,b,c,d|" + (0..<40).map(String.init).joined(separator: ","))
    }

    @Test("results of iterators from scripts and from the engine have one shape")
    func iteratorResults() throws {
        let context = JSContext()
        let shape = context.interpreter.realm.shapes.iteratorResult
        let sources = [
            "[1][Symbol.iterator]().next()", "(function* () { yield 1; })().next()",
            "((value) => ({ value, done: false }))(1)",
        ]
        for source in sources {
            guard case .object(let object) = try context.evaluate(source) else {
                Issue.record("\(source) is no object")
                continue
            }
            #expect(object.shape === shape)
            context.setGlobal("result", value: .object(object))
            #expect(
                try context.evaluate("JSON.stringify(result)").description == #"{"value":1,"done":false}"#
            )
        }
    }

    @Test("object rest copies enumerable data properties in order and falls back for exotic sources")
    func objectRestCopies() throws {
        let result = try JSContext().evaluate(
            """
            const sym = Symbol('s');
            const out = [];

            const plain = { a: 1, b: 2, c: 3, d: 4 };
            const { a, ...r1 } = plain;
            const { b, d, ...r2 } = plain;
            const { a: x1, b: x2, c: x3, d: x4, ...rEmpty } = plain;
            const { missing, ...rNone } = plain;
            out.push(a, Object.keys(r1).join(), Object.values(r1).join());
            out.push(Object.keys(r2).join(), Object.values(r2).join());
            out.push(Object.keys(rEmpty).length, Object.keys(rNone).join());

            const frozen = Object.freeze({ p: 1, q: 2, r: 3 });
            const { p, ...rFrozen } = frozen;
            out.push(Object.keys(rFrozen).join(), Object.isExtensible(rFrozen));

            const withSym = { a: 1, 2: 'two', 1: 'one', [sym]: 9, b: 2 };
            const { a: sa, ...rSym } = withSym;
            out.push(Reflect.ownKeys(rSym).map(String).join(), rSym[sym]);

            let getterCalls = 0;
            const withGetter = { a: 1, get b() { getterCalls++; return 2; }, c: 3 };
            const { a: ga, ...rGet } = withGetter;
            out.push(getterCalls, rGet.b, Object.keys(rGet).join());

            const dict = { a: 1, b: 2, c: 3, d: 4 };
            delete dict.b;
            const { a: da, ...rDict } = dict;
            out.push(Object.keys(rDict).join());

            class Hidden { #x = 1; a = 2; b = 3; static has(o) { return #x in o; } }
            const { a: ha, ...rHidden } = new Hidden();
            out.push(Object.keys(rHidden).join(), Hidden.has(rHidden) ? 'bad' : 'ok');

            const key = 'b';
            const { [key]: dyn, ...rDyn } = plain;
            out.push(dyn, Object.keys(rDyn).join());

            const pTarget = { a: 1, b: 2, c: 3 };
            const { a: pa, ...rProxy } = new Proxy(pTarget, {});
            out.push(Object.keys(rProxy).join());

            const { ...rAll } = plain;
            out.push(Object.keys(rAll).join());

            out.join('|');
            """
        )
        #expect(
            result.description
                == "1|b,c,d|2,3,4|a,c|1,3|0|a,b,c,d|q,r|true|1,2,b,Symbol(s)|9|1|2|b,c|c,d|b|ok|2|a,c,d|b,c|a,b,c,d"
        )
    }

    @Test("object rest registers kept object values for cycle collection")
    func objectRestCycleCollection() throws {
        let context = JSContext()
        weak var restWeak: JSObject?
        do {
            let made = try context.evaluate(
                """
                (() => {
                    const a = { drop: {}, child: {} };
                    const { drop, ...b } = a;
                    b.child.back = b;
                    return b;
                })();
                """
            )
            if case .object(let r) = made { restWeak = r }
        }
        #expect(restWeak != nil)
        context.collectCycles()
        #expect(restWeak == nil)
    }

    @Test("Object.assign preserves setters, non-writable checks, order, and prototype rules")
    func objectAssignSemantics() throws {
        let result = try JSContext().evaluate(
            """
            const out = [];
            const o = Object.assign({}, { a: 1, b: 2 }, { b: 20, c: 3 });
            out.push(Object.keys(o).join(), Object.values(o).join());

            const same = { x: 1, y: 2 };
            out.push(Object.assign(same, same) === same, same.x + same.y);
            const replacement = { x: {}, y: 7 };
            Object.assign(same, replacement);
            out.push(same.x === replacement.x, same.y);

            const frozenSrc = Object.freeze({ m: 5, n: 6 });
            const fromFrozen = Object.assign({}, frozenSrc);
            fromFrozen.m = 7;
            out.push(fromFrozen.m, Object.isExtensible(fromFrozen));

            // Inherited setter on prototype must be invoked rather than shadowed.
            let setterSaw = null;
            const protoWithSetter = { set b(v) { setterSaw = v; } };
            const targetSetter = Object.create(protoWithSetter);
            Object.assign(targetSetter, { a: 1, b: 42 });
            out.push(targetSetter.a, setterSaw, Object.hasOwn(targetSetter, 'b'));

            // Only the second write reaches the proxy. Its failure leaves the first write in place.
            const protoRO = Object.create(null, { b: { value: 1, writable: false } });
            let traps = "";
            const proxy = new Proxy(protoRO, {
                set(target, key, value, receiver) {
                    traps += key;
                    return Reflect.set(target, key, value, receiver);
                }
            });
            for (const parent of [protoRO, proxy]) {
                const middle = Object.create(parent, { a: { value: 0, writable: true } });
                const receiver = Object.create(middle);
                let threwRO = false;
                try { Object.assign(receiver, { a: 1, b: 2, c: 3 }); } catch (e) { threwRO = e instanceof TypeError; }
                out.push(threwRO, receiver.a, middle.a, Object.keys(receiver).join());
            }
            out.push(traps);

            // Inherited frozen array length must throw when assigned via Object.assign.
            const frozenArr = Object.freeze([1, 2]);
            let threwArrLen = false;
            try { Object.assign(Object.create(frozenArr), { length: 5 }); } catch (e) { threwArrLen = e instanceof TypeError; }
            out.push(threwArrLen);

            // Non-extensible target rejects new keys but updates existing writable keys.
            const sealed = Object.seal({ a: 1 });
            Object.assign(sealed, { a: 9 });
            let threwSealed = false;
            try { Object.assign(sealed, { b: 2 }); } catch (e) { threwSealed = e instanceof TypeError; }
            out.push(sealed.a, threwSealed);

            // Source with index keys, symbols, and non-enumerable properties.
            const sym = Symbol('k');
            const exotic = { b: 1, 2: 'two', 1: 'one', [sym]: 7 };
            Object.defineProperty(exotic, 'hidden', { value: 99, enumerable: false });
            const copiedExotic = Object.assign({}, exotic);
            out.push(Reflect.ownKeys(copiedExotic).map(String).join(), copiedExotic[sym], Object.hasOwn(copiedExotic, 'hidden'));

            // Source getter runs once in order.
            let gets = 0;
            const withGetter = { a: 1, get b() { gets++; return 5; } };
            const copiedGetter = Object.assign({}, withGetter);
            out.push(gets, copiedGetter.b);

            // Null/undefined sources are skipped.
            out.push(Object.keys(Object.assign({}, null, undefined, { z: 8 })).join());

            // Non-writable own property throws.
            const targetOwnRO = {};
            Object.defineProperty(targetOwnRO, 'a', { value: 1, writable: false });
            let threwOwnRO = false;
            try { Object.assign(targetOwnRO, { a: 2 }); } catch (e) { threwOwnRO = e instanceof TypeError; }
            out.push(threwOwnRO);

            out.join('|');
            """
        )
        #expect(
            result.description
                == "a,b,c|1,20,3|true|3|true|7|7|true|1|42|false|true|1|0|a|true|1|0|a|b|true|9|true|1,2,b,Symbol(k)|7|false|1|5|z|true"
        )
    }

    @Test("Object.keys, values, entries, and getOwnPropertyNames follow spec order and getter rules")
    func objectEnumerationFastPaths() throws {
        let result = try JSContext().evaluate(
            """
            const out = [];
            out.push(Object.keys({}).length, Object.values({}).length, Object.entries({}).length);

            const plain = { b: 1, a: 2, c: 3 };
            out.push(Object.keys(plain).join(), Object.values(plain).join());
            out.push(Object.entries(plain).map(([k, v]) => k + ':' + v).join());
            out.push(Object.getOwnPropertyNames(plain).join());

            // Non-enumerable data and non-enumerable getter must not appear or run.
            let hiddenCalls = 0;
            const mixed = { a: 1, b: 2 };
            Object.defineProperty(mixed, 'h', { value: 9, enumerable: false });
            Object.defineProperty(mixed, 'hg', { get() { hiddenCalls++; return 8; }, enumerable: false });
            const sym = Symbol('s');
            mixed[sym] = 10;
            out.push(Object.keys(mixed).join(), Object.values(mixed).join());
            out.push(Object.entries(mixed).map(([k, v]) => k + ':' + v).join());
            out.push(Object.getOwnPropertyNames(mixed).join(), hiddenCalls);

            // Enumerable getter runs in order and observes live mutation.
            const live = {
                a: 1,
                get b() { this.c = 99; return 2; },
                c: 3,
            };
            out.push(Object.values(live).join());
            const live2 = {
                a: 1,
                get b() { this.c = 77; return 2; },
                c: 3,
            };
            out.push(Object.entries(live2).map(([k, v]) => k + ':' + v).join());

            // Dictionary object (deleted + re-added).
            const dict = { a: 1, b: 2, c: 3 };
            delete dict.b;
            dict.b = 4;
            out.push(Object.keys(dict).join(), Object.values(dict).join());

            // Index keys sort ascending before string keys.
            const indexed = { b: 1, 10: 'ten', 2: 'two', a: 2 };
            out.push(Object.keys(indexed).join(), Object.values(indexed).join());
            out.push(Object.entries(indexed).map(([k, v]) => k + ':' + v).join());

            // Private fields are omitted.
            class Box { #p = 1; x = 2; y = 3; }
            const box = new Box();
            out.push(Object.keys(box).join(), Object.values(box).join());
            out.push(Object.entries(box).map(([k, v]) => k + ':' + v).join());

            out.join('|');
            """
        )
        #expect(
            result.description
                == "0|0|0|b,a,c|1,2,3|b:1,a:2,c:3|b,a,c|a,b|1,2|a:1,b:2|a,b,h,hg|0|1,2,99|a:1,b:2,c:77|a,c,b|1,3,4|2,10,b,a|two,ten,1,2|2:two,10:ten,b:1,a:2|x,y|2,3|x:2,y:3"
        )
    }

    @Test("Object.values and Object.entries keep object values participating in cycle collection")
    func objectValuesAndEntriesCycles() throws {
        let context = JSContext()
        weak var valuesWeak: JSObject?
        weak var entriesWeak: JSObject?
        do {
            let made = try context.evaluate(
                """
                (() => {
                    const o = { a: {}, b: {} };
                    const vals = Object.values(o);
                    const ents = Object.entries(o);
                    o.a.back = vals;
                    o.b.back = ents;
                    return [vals, ents];
                })();
                """
            )
            if case .object(let list) = made,
                case .object(let lv) = list.elements[0],
                case .object(let le) = list.elements[1]
            {
                valuesWeak = lv
                entriesWeak = le
            }
        }
        #expect(valuesWeak != nil && entriesWeak != nil)
        context.collectCycles()
        #expect(valuesWeak == nil)
        #expect(entriesWeak == nil)
    }

    @Test("Object.fromEntries fast path handles duplicates, __proto__, and falls back cleanly")
    func objectFromEntriesSemantics() throws {
        let result = try JSContext().evaluate(
            """
            const out = [];
            out.push(Object.keys(Object.fromEntries([])).length);
            const single = Object.fromEntries([['x', 7]]);
            out.push(single.x, Object.keys(single).join());
            const multi = Object.fromEntries([['a', 1], ['b', 2], ['a', 3]]);
            out.push(Object.keys(multi).join(), Object.values(multi).join());
            const proto = Object.fromEntries([['__proto__', 5]]);
            out.push(Object.hasOwn(proto, '__proto__'), proto.__proto__, Object.getPrototypeOf(proto) === Object.prototype);
            const map = new Map([['m', 9]]);
            out.push(Object.fromEntries(map).m);
            const nonStr = Object.fromEntries([[{ toString: () => 'k' }, 11]]);
            out.push(nonStr.k);
            const hole = [, 1];
            Array.prototype[0] = 'h';
            const fromHole = Object.fromEntries([hole]);
            delete Array.prototype[0];
            out.push(fromHole.h);
            out.join('|');
            """
        )
        #expect(result.description == "0|7|x|a,b|3,2|true|5|true|9|11|1")
    }

    @Test("reconfigured accessor-to-data objects copy and enumerate live slots and collect cycles")
    func reconfiguredAccessorToDataFastPaths() throws {
        let context = JSContext()
        let result = try context.evaluate(
            """
            const o = { get a() { return 1; }, b: 2 };
            Object.defineProperty(o, 'a', { value: 10, writable: true, enumerable: true, configurable: true });
            const { missing, ...rAll } = o;
            const { b, ...rOnlyA } = o;
            const assigned = Object.assign({ x: 0 }, o);
            const assignedEmpty = Object.assign({}, o);
            const shared = { ...o };
            [
                Object.values(o).join(),
                Object.entries(o).map(([k, v]) => k + ':' + v).join(),
                rAll.a + ',' + rAll.b,
                rOnlyA.a + ',' + Object.keys(rOnlyA).join(),
                assigned.x + ',' + assigned.a + ',' + assigned.b,
                assignedEmpty.a + ',' + assignedEmpty.b,
                shared.a + ',' + shared.b,
            ].join('|');
            """
        )
        #expect(result.description == "10,2|a:10,b:2|10,2|10,a|0,10,2|10,2|10,2")

        // Verify `copyStored` checks the actual slot of `a` (not abandoned accessor slot 0) for `holdsObjects`.
        weak var restWeak: JSObject?
        do {
            let made = try context.evaluate(
                """
                (() => {
                    const src = { get a() { return 1; }, b: 2 };
                    Object.defineProperty(src, 'a', { value: {}, writable: true, enumerable: true, configurable: true });
                    const { b, ...rest } = src;
                    rest.a.back = rest;
                    return rest;
                })();
                """
            )
            if case .object(let r) = made { restWeak = r }
        }
        #expect(restWeak != nil)
        context.collectCycles()
        #expect(restWeak == nil)
    }

    @Test(
        "object and array pooling resets state cleanly and disables when WeakRef or FinalizationRegistry exist"
    )
    func objectPoolingInvariants() throws {
        // Repeated allocation and release must not leak prior properties, elements, or prototypes.
        let context = JSContext()
        let result = try context.evaluate(
            """
            (() => {
                let lastObj = null;
                let lastArr = null;
                for (let i = 0; i < 600; i++) {
                    const o = { a: i, next: i % 5 ? lastObj : null };
                    const a = [i, i + 1];
                    if (i === 599) {
                        lastObj = o;
                        lastArr = a;
                    } else {
                        lastObj = i % 5 === 0 ? null : o;
                        lastArr = null;
                    }
                }
                const freshObj = {};
                const freshArr = [];
                const protoCheck = Object.getPrototypeOf(freshObj) === Object.prototype
                    && Object.getPrototypeOf(freshArr) === Array.prototype;
                const emptyCheck = Object.keys(freshObj).length === 0
                    && freshArr.length === 0
                    && !('a' in freshObj)
                    && freshArr[0] === undefined;
                const shapeCheck = lastObj.a === 599 && lastArr[0] === 599 && lastArr[1] === 600;
                return [protoCheck, emptyCheck, shapeCheck].join('|');
            })();
            """
        )
        #expect(result.description == "true|true|true")

        // WeakMap/WeakSet keys and WeakRef targets must keep distinct identities and release cleanly.
        let weakContext = JSContext()
        let weakCheck = try weakContext.evaluate(
            """
            (() => {
                const wm = new WeakMap();
                const ws = new WeakSet();
                let seen = 0;
                for (let i = 0; i < 400; i++) {
                    const k = { i };
                    if (wm.has(k) || ws.has(k)) seen++;
                    wm.set(k, i);
                    ws.add(k);
                }
                const wr = new WeakRef({ tag: 42 });
                const fr = new FinalizationRegistry(() => {});
                const target = { t: 1 };
                fr.register(target, 'tok');
                const after = [];
                for (let i = 0; i < 400; i++) after.push({ v: i });
                return [seen, wr.deref()?.tag ?? 'gone', after.length, after[399].v].join('|');
            })();
            """
        )
        #expect(weakCheck.description == "0|42|400|399")
    }

    @Test("function and class pooling resets closures, prototypes, scopes, and cross-realm state")
    func functionAndClassPoolingInvariants() throws {
        // 1. Arrow and constructor functions with mutated captured variables and lazy `prototype`s.
        let context = JSContext()
        let result = try context.evaluate(
            """
            (() => {
                const makeArrow = (start) => {
                    let n = start;
                    return () => ++n;
                };
                const makeCtor = (start) => {
                    let n = start;
                    return function Ctor(x) { return n + x; };
                };
                let lastArrow = null;
                let lastCtor = null;
                let leaked = 0;
                for (let i = 0; i < 600; i++) {
                    const a = makeArrow(i);
                    const c = makeCtor(i);
                    if (a() !== i + 1 || c(10) !== i + 10) leaked++;
                    if (Object.hasOwn(a, 'prototype')) leaked++;
                    if (i === 50) c.prototype.marker = 'old';
                    if (i === 51 && c.prototype.marker !== undefined) leaked++;
                    if (i % 7 === 0) {
                        lastArrow = a;
                        lastCtor = c;
                    }
                }
                const freshArrow = (x) => x;
                const freshCtor = function (x) { return x; };
                freshCtor.added = 1;
                const anotherCtor = function (x) { return x; };
                return [
                    leaked,
                    lastArrow(),
                    lastCtor(1),
                    typeof freshArrow.prototype,
                    freshCtor.name,
                    anotherCtor.added === undefined,
                ].join('|');
            })();
            """
        )
        #expect(result.description == "0|597|596|undefined|freshCtor|true")

        // 2. WeakMap/WeakSet keys and WeakRef/FinalizationRegistry preserve distinct function identities.
        let weakContext = JSContext()
        let weakResult = try weakContext.evaluate(
            """
            (() => {
                const wm = new WeakMap();
                const ws = new WeakSet();
                let collisions = 0;
                for (let i = 0; i < 400; i++) {
                    const f = () => i;
                    if (wm.has(f) || ws.has(f)) collisions++;
                    wm.set(f, i);
                    ws.add(f);
                }
                const wr = new WeakRef(() => 99);
                const fr = new FinalizationRegistry(() => {});
                const target = () => 1;
                fr.register(target, 'tok');
                for (let i = 0; i < 400; i++) (() => i)();
                return [collisions, wr.deref()?.() ?? 'gone'].join('|');
            })();
            """
        )
        #expect(weakResult.description == "0|99")

        // 3. Cross-realm function pooling clears cleanly on collectCycles and never leaks realm identity.
        let other = self.context()
        let host = self.context()
        host.setGlobal("otherMake", value: try other.evaluate("((v) => () => v)"))
        for round in 0..<3 {
            #expect(try host.evaluate("otherMake(\(round))()").description == "\(round)")
            _ = try host.evaluate("disturb()")
            _ = try other.evaluate("disturb()")
        }

        // 4. Classes with heritage, fields, static blocks, computed keys, private members, and cycle passes.
        let classResult = try host.evaluate(
            """
            (() => {
                class Base {
                    static baseTag = 'B';
                    baseVal = 10;
                    greet() { return this.baseVal; }
                }
                let sum = 0;
                for (let i = 0; i < 120; i++) {
                    if (i === 40 || i === 80) disturb();
                    const key = 'm' + (i & 3);
                    const Sub = class Local extends Base {
                        static k = i;
                        static { this.k += 1; }
                        #secret = i;
                        f = i + 2;
                        [key]() { return this.#secret + this.f; }
                        get v() { return super.greet() + this.f; }
                    };
                    const inst = new Sub();
                    sum += Sub.k + inst.v + inst[key]() + (inst instanceof Base ? 1 : 0);
                }
                const NullBase = class extends null {
                    constructor() { return Object.create(new.target.prototype); }
                    static s = 7;
                };
                return [sum, NullBase.s, Object.getPrototypeOf(NullBase.prototype) === null].join('|');
            })();
            """
        )
        // Sum over i=0..119: (i+1) + (10+i+2) + (i+i+2) + 1 = 4i + 16 -> 4*(119*120/2) + 120*16 = 28560 + 1920 = 30480
        #expect(classResult.description == "30480|7|true")
    }

    @Test(
        "Object direct bodies respect prototype mutations, non-enumerables, integrity, and defineProperty rules"
    )
    func objectDirectBodyEdgeCases() throws {
        let context = JSContext()
        let result = try context.evaluate(
            """
            const out = [];

            // Object.defineProperty fast path and Object.prototype descriptor-key invalidation.
            const target = {};
            Object.defineProperty(target, 'h', { value: 9, enumerable: false });
            const descH = Object.getOwnPropertyDescriptor(target, 'h');
            out.push(target.h, descH.enumerable, descH.writable, descH.configurable);
            let mixedErr = '';
            try { Object.defineProperty(target, 'bad', { value: 1, get() { return 2; } }); } catch (e) { mixedErr = e.name; }
            out.push(mixedErr);
            Object.prototype.enumerable = true;
            Object.defineProperty(target, 'inh', { value: 5 });
            delete Object.prototype.enumerable;
            out.push(Object.getOwnPropertyDescriptor(target, 'inh').enumerable);

            // Non-extensible target and existing non-configurable property.
            const sealed = Object.freeze({ fixed: 1 });
            let frozenErr = '';
            try { Object.defineProperty(sealed, 'fixed', { value: 2 }); } catch (e) { frozenErr = e.name; }
            let extErr = '';
            try { Object.defineProperty(sealed, 'extra', { value: 2 }); } catch (e) { extErr = e.name; }
            out.push(frozenErr, extErr);

            // Object.assign fast path and Object.prototype shadowing invalidation.
            const merged = Object.assign({}, { a: 1, b: 2 }, { b: 3, c: 4 });
            out.push(merged.a, merged.b, merged.c);
            Object.defineProperty(Object.prototype, 'ro', { value: 10, writable: false, configurable: true });
            let assignErr = '';
            try { Object.assign({}, { a: 1 }, { ro: 2 }); } catch (e) { assignErr = e.name; }
            delete Object.prototype.ro;
            out.push(assignErr);

            // Object.freeze / isFrozen / isSealed / hasOwn on ordinary, sealed, accessor, array, and primitives.
            const acc = {};
            Object.defineProperty(acc, 'g', { get() { return 1; }, configurable: false });
            Object.preventExtensions(acc);
            const nonCfgWritable = { w: 1 };
            Object.defineProperty(nonCfgWritable, 'w', { configurable: false, writable: true });
            Object.preventExtensions(nonCfgWritable);
            const emptyFrozen = Object.freeze({});
            out.push(
                Object.isFrozen(emptyFrozen),
                Object.isSealed(emptyFrozen),
                Object.isFrozen(acc),
                Object.isSealed(acc),
                Object.isFrozen(nonCfgWritable),
                Object.isSealed(nonCfgWritable),
                Object.isFrozen(42),
                Object.isSealed('x'),
                Object.hasOwn(target, 'h'),
                Object.hasOwn(target, 'toString'),
                Object.hasOwn([10, 20], 'length'),
                Object.hasOwn([10, 20], '0'),
                Object.hasOwn([10, 20], '2')
            );

            // Object.assign / spread / rest with non-enumerables, getters, and symbols.
            const sym = Symbol('k');
            const src = { a: 1, [sym]: 2, get g() { return this.a * 10; } };
            Object.defineProperty(src, 'hidden', { value: 9, enumerable: false });
            const spreadObj = { ...src, a: 3, d: 4 };
            const { a, ...restObj } = spreadObj;
            out.push(
                a,
                spreadObj.g,
                spreadObj[sym],
                Object.hasOwn(spreadObj, 'hidden'),
                restObj.g,
                restObj.d,
                Object.keys(restObj).join(',')
            );

            out.join('|');
            """
        )
        #expect(
            result.description
                == "9|false|false|false|TypeError|true|TypeError|TypeError|1|3|4|TypeError|true|true|true|true|false|true|true|true|true|false|true|true|false|3|10|2|false|10|4|g,d"
        )
    }

    @Test("cached class plans, lazy function names, and dead class-pair reclamation preserve semantics")
    func classPlanCachingLazyNamesAndDeadPairReclamation() throws {
        // 1. Repeated class definitions trigger dead class-pair reclamation while keeping live
        //    instances, prototypes, constructors, subclasses, escaped methods, and WeakMap keys intact.
        let context = self.context()
        let result = try context.evaluate(
            """
            (() => {
                let keptInstance = null;
                let keptProto = null;
                let keptCtor = null;
                let keptMethod = null;
                let keptSub = null;
                const wm = new WeakMap();
                let wmCollisions = 0;
                let sum = 0;

                for (let i = 0; i < 260; i++) {
                    if (i === 130) disturb();
                    const C = class Item {
                        static count = i;
                        val = i * 2;
                        static { this.count += 1; }
                        read() { return this.val; }
                        get doubled() { return this.val * 2; }
                    };
                    if (wm.has(C) || wm.has(C.prototype)) wmCollisions++;
                    wm.set(C, i);
                    wm.set(C.prototype, i + 1000);
                    sum += C.count + C.name.length + new C().read() + new C().doubled;

                    if (i === 10) keptInstance = new C();
                    if (i === 20) keptProto = C.prototype;
                    if (i === 30) keptCtor = C;
                    if (i === 40) keptMethod = C.prototype.read;
                    if (i === 50) keptSub = class Child extends C { extra() { return this.read() + 1; } };
                }

                // Lazy function name caching, override, delete, bind, and native names.
                const Named = class Alpha { m() {} get g() { return 1; } };
                const n0 = Named.name;
                const n1 = Named.name;
                Object.defineProperty(Named, 'name', { value: 'Beta', configurable: true });
                const n2 = Named.name;
                delete Named.name;
                const n3 = Named.name;
                const bound = Named.prototype.m.bind(null);
                const getterDesc = Object.getOwnPropertyDescriptor(Named.prototype, 'g');

                // Edge cases that must bypass fast prototype / static field caches cleanly.
                let edgeOk = 0;
                for (let round = 0; round < 3; round++) {
                    class Pair {
                        _x = round;
                        get x() { return this._x; }
                        set x(v) { this._x = v; }
                    }
                    const p = new Pair();
                    p.x = round + 5;
                    if (p.x === round + 5) edgeOk++;

                    class Dup {
                        m() { return 1; }
                        m() { return 2 + round; }
                    }
                    if (new Dup().m() === 2 + round) edgeOk++;

                    class CustomCtorGetter {
                        get ['constructor']() { return 77 + round; }
                    }
                    if (new CustomCtorGetter().constructor === 77 + round) edgeOk++;

                    class StaticName {
                        static name = 'Custom' + round;
                    }
                    if (StaticName.name === 'Custom' + round) edgeOk++;

                    let threw = false;
                    try {
                        class FrozenStatic {
                            static { Object.preventExtensions(this); }
                            static k = 1;
                        }
                        void FrozenStatic;
                    } catch (e) {
                        threw = e instanceof TypeError;
                    }
                    if (threw) edgeOk++;
                }

                return [
                    wmCollisions,
                    keptInstance.read(),
                    keptInstance.constructor.count,
                    keptProto.constructor.count,
                    new keptProto.constructor().doubled,
                    new keptCtor().read(),
                    keptMethod.call({ val: 99 }),
                    new keptSub().extra(),
                    n0 === 'Alpha' && n1 === 'Alpha',
                    n2,
                    n3,
                    bound.name,
                    getterDesc.get.name,
                    Array.prototype.map.name,
                    edgeOk,
                ].join('|');
            })();
            """
        )
        #expect(
            result.description
                == "0|20|11|21|80|60|99|101|true|Beta||bound m|get g|map|15"
        )

        // 2. WeakRef / FinalizationRegistry disable dead-pair pooling and preserve cycle collection.
        let weakContext = JSContext()
        let weakResult = try weakContext.evaluate(
            """
            (() => {
                const refs = [];
                for (let i = 0; i < 150; i++) {
                    const C = class Tracked { static k = i; m() { return i; } };
                    if (i === 75) refs.push(new WeakRef(C));
                }
                return refs[0].deref()?.k ?? -1;
            })();
            """
        )
        #expect(weakResult.description == "75")
    }

    @Test("pooled arrays always start with length zero")
    func pooledArraysResetLength() throws {
        let context = JSContext()
        let result = try context.evaluate(
            """
            (() => {
                const restLength = (...rest) => rest.length;

                // 1. Cycle-collected arrays recycled via detachForPoolAfterCollection.
                for (const size of [11, 5]) {
                    const source = Array.from({ length: size }, (_, idx) => idx + 1);
                    for (let i = 0; i < 40000; i++) {
                        const a = source.slice();
                        const b = { ref: a };
                        a.self = b;
                    }
                    for (let i = 0; i < 64; i++) {
                        const fresh = [];
                        if (fresh.length !== 0) return `cycle-empty-${size}:${fresh.length}`;
                        const len = restLength(1, 2, 3);
                        if (len !== 3) return `cycle-rest-${size}:${len}`;
                    }
                }

                // 2. Holey null-prototype arrays recycled via resetEmptyObjectFieldsForPool.
                for (const size of [11, 5]) {
                    for (let i = 0; i < 32; i++) {
                        let holey = new Array(size);
                        Object.setPrototypeOf(holey, null);
                        holey = 0;
                        const fresh = [];
                        if (fresh.length !== 0) return `holey-empty-${size}:${fresh.length}`;
                        const len = restLength(1, 2, 3);
                        if (len !== 3) return `holey-rest-${size}:${len}`;
                    }
                }

                return 'ok';
            })();
            """
        )
        #expect(result.description == "ok")
    }

    @Test("JSObject fits in 80 bytes and keeps packed built-in slot refs accurate across reuse")
    func jsObjectSizeAndPackedBuiltinSlotRefs() throws {
        #expect(class_getInstanceSize(JSObject.self) == 80)

        let context = JSContext()
        let proxyValue = try context.evaluate("new Proxy({ x: 1 }, { get: (t, k) => k === 'x' ? 42 : t[k] })")
        let setValue = try context.evaluate("new Set([1, 2])")
        let weakMapValue = try context.evaluate("new WeakMap()")
        let plainValue = try context.evaluate("({ a: 1 })")

        guard case .object(let proxyObj) = proxyValue,
            case .object(let setObj) = setValue,
            case .object(let weakMapObj) = weakMapValue,
            case .object(let plainObj) = plainValue
        else {
            Issue.record("expected object values")
            return
        }

        #expect(proxyObj.isProxy)
        #expect(proxyObj.proxyRef != nil)
        #expect(proxyObj.collectionRef == nil)
        #expect(proxyObj.weakCollectionRef == nil)

        #expect(!setObj.isProxy)
        #expect(setObj.proxyRef == nil)
        #expect(setObj.collectionRef != nil)
        #expect(setObj.weakCollectionRef == nil)

        #expect(!weakMapObj.isProxy)
        #expect(weakMapObj.proxyRef == nil)
        #expect(weakMapObj.collectionRef == nil)
        #expect(weakMapObj.weakCollectionRef != nil)

        #expect(!plainObj.isProxy)
        #expect(plainObj.proxyRef == nil)
        #expect(plainObj.collectionRef == nil)
        #expect(plainObj.weakCollectionRef == nil)

        let reused = try context.evaluate(
            """
            (() => {
                for (let i = 0; i < 200; i++) {
                    const s = new Set([i, i + 1]);
                    if (!s.has(i) || s.size !== 2) return 'set';
                    const m = new Map([['k', i]]);
                    if (m.get('k') !== i || m.size !== 1) return 'map';
                    const p = new Proxy({ v: i }, { get: (t, k) => t[k] + 1 });
                    if (p.v !== i + 1) return 'proxy';
                    const wm = new WeakMap();
                    const key = { i };
                    wm.set(key, i);
                    if (wm.get(key) !== i) return 'weakmap';
                    const o = { n: i };
                    if (typeof o.size !== 'undefined' || o.n !== i) return 'plain';
                }
                const rx = /abc/g;
                rx.compile('xyz', 'i');
                return rx.test('XYZ') && !rx.global ? 'ok' : 'regexp';
            })();
            """
        )
        #expect(reused.description == "ok")
    }

    @Test("shallow built-in objects release their packed built-in records on deinit")
    func shallowBuiltinSlotRecordsReleasedOnDeinit() throws {
        let context = JSContext()
        weak var weakMapRecord: JSWeakCollection?
        weak var weakSetRecord: JSWeakCollection?
        weak var mapRecord: JSCollection?
        weak var setRecord: JSCollection?
        weak var promiseRecord: JSPromise?

        do {
            guard case .object(let weakMap) = try context.evaluate("new WeakMap()"),
                case .object(let weakSet) = try context.evaluate("new WeakSet()"),
                case .object(let map) = try context.evaluate("new Map([['a', 1]])"),
                case .object(let set) = try context.evaluate("new Set([1, 2])"),
                case .object(let promise) = try context.evaluate("Promise.resolve(42)")
            else {
                Issue.record("expected built-in objects")
                return
            }
            weakMapRecord = weakMap.weakCollection
            weakSetRecord = weakSet.weakCollection
            mapRecord = map.collection
            setRecord = set.collection
            promiseRecord = promise.promise
            #expect(weakMapRecord != nil)
            #expect(weakSetRecord != nil)
            #expect(mapRecord != nil)
            #expect(setRecord != nil)
            #expect(promiseRecord != nil)
        }

        #expect(weakMapRecord == nil)
        #expect(weakSetRecord == nil)
        #expect(mapRecord == nil)
        #expect(setRecord == nil)
        #expect(promiseRecord == nil)
    }

    @Test("sort, Object.assign, Proxy invariants, and groupBy preserve semantics on fast paths")
    func fastPathObjectAssignSortProxyAndGroupBy() throws {
        let result = try JSContext().evaluate(
            """
            // 1. Stable sort > 16 elements (comparator + default string sort + undefined)
            const pairs = [];
            for (let i = 0; i < 40; i++) pairs.push({ k: (i * 7) % 10, id: i });
            pairs.sort((a, b) => a.k - b.k);
            let stable = true;
            for (let i = 1; i < pairs.length; i++) {
                if (pairs[i].k < pairs[i - 1].k || (pairs[i].k === pairs[i - 1].k && pairs[i].id < pairs[i - 1].id)) {
                    stable = false;
                }
            }
            const mixed = [10, undefined, 2, "b", "\u{00e9}", 1, undefined].sort();
            const textOk = mixed.slice(0, 5).join(",") === "1,10,2,b,\u{00e9}" && mixed[5] === undefined && mixed[6] === undefined;

            // 2. Object.assign: same-shape, all-existing, mixed, and non-writable rejection
            const a1 = { x: 1, y: { v: 2 }, z: "hi" };
            const a2 = { x: 3, y: 4, z: { w: 5 } };
            Object.assign(a1, a2);
            const sameShapeOk = a1.x === 3 && a1.y === 4 && a1.z.w === 5;
            const a3 = { x: 10, y: 20, extra: 30 };
            Object.assign(a3, { x: 11, y: 22 });
            Object.assign(a3, { y: 23, added: 40 });
            const assignMixOk = a3.x === 11 && a3.y === 23 && a3.extra === 30 && a3.added === 40;
            const frozenTarget = Object.defineProperty({}, "k", { value: 1, writable: false, configurable: false });
            let assignRejected = false;
            try { Object.assign(frozenTarget, { k: 2 }); } catch (e) { assignRejected = e instanceof TypeError; }

            // 3. Proxy get/set/has/ownKeys fast paths and invariant enforcement
            const plain = { a: 1, b: 2 };
            const pPlain = new Proxy(plain, {
                get(t, k, r) { return Reflect.get(t, k, r); },
                set(t, k, v) { t[k] = v + 1; return true; },
                has(t, k) { return k === "extra" || k in t; },
                ownKeys(t) { return Reflect.ownKeys(t); },
            });
            pPlain.a = 9;
            const proxyPlainOk = pPlain.a === 10 && ("extra" in pPlain) && !("nope" in pPlain) && Object.keys(pPlain).join(",") === "a,b";
            const fixed = Object.defineProperty({}, "c", { value: 7, writable: false, configurable: false });
            const pFixed = new Proxy(fixed, {
                get() { return 8; },
                set() { return true; },
                has() { return false; },
                ownKeys() { return []; },
            });
            let invGet = false, invSet = false, invHas = false, invKeys = false;
            try { void pFixed.c; } catch (e) { invGet = e instanceof TypeError; }
            try { pFixed.c = 9; } catch (e) { invSet = e instanceof TypeError; }
            try { void ("c" in pFixed); } catch (e) { invHas = e instanceof TypeError; }
            try { Reflect.ownKeys(pFixed); } catch (e) { invKeys = e instanceof TypeError; }

            // 4. Object.groupBy / Map.groupBy with primitives, objects, and mutation
            const objG = Object.groupBy([1, 2, 3, 4], x => x & 1 ? "odd" : "even");
            const mapG = Map.groupBy([1, 2, 3, 4], x => x % 2);
            const objs = [{ n: 1 }, { n: 2 }, { n: 3 }];
            const objG2 = Object.groupBy(objs, (o, i) => { if (i === 0) objs.push({ n: 4 }); return o.n > 1 ? "hi" : "lo"; });
            const groupOk = objG.odd.join(",") === "1,3" && objG.even.join(",") === "2,4"
                && mapG.get(1).join(",") === "1,3" && mapG.get(0).join(",") === "2,4"
                && objG2.lo.length === 1 && objG2.hi.length === 3;

            [stable, textOk, sameShapeOk, assignMixOk, assignRejected, proxyPlainOk, invGet, invSet, invHas, invKeys, groupOk].join(",");
            """
        )
        #expect(result.description == "true,true,true,true,true,true,true,true,true,true,true")
    }

    @Test("recycled loop scopes, closures, and literal objects preserve bindings and collect real cycles")
    func recycledScopesClosuresAndCycleSafety() throws {
        let context = JSContext()
        // 1. Repeated per-iteration loop captures + subsequent `with` scope reuse
        let captureResult = try context.evaluate(
            """
            function runCaptures() {
                const fns = [];
                for (let idx = 0; idx < 1200; idx++) fns.push(() => idx);
                let total = 0;
                for (const fn of fns) total += fn();
                return total;
            }
            let sum = 0;
            for (let round = 0; round < 4; round++) sum += runCaptures();
            let withResult = 0;
            const box = { alpha: 42 };
            with (box) {
                withResult = alpha + (typeof idx === 'undefined' ? 1 : 0);
            }
            [sum, withResult].join(',');
            """
        )
        #expect(captureResult.description == "2877600,43")

        // 2. Real object-literal cycle and self-referencing closure cycle are reclaimed by collectCycles
        let cycleResult = try context.evaluate(
            """
            let weakObj, weakClosure;
            (function () {
                const a = { v: 1, peer: null };
                const b = { v: 2, peer: a };
                a.peer = b;
                weakObj = new WeakRef(a);

                let selfFn;
                selfFn = () => selfFn;
                weakClosure = new WeakRef(selfFn);
            })();
            // Interleave short-lived pooled object literals.
            let node = { v: 0, next: null, tag: 'x' };
            for (let i = 0; i < 3000; i++) node = { v: i, next: i % 8 ? node : null, tag: 'x' };
            node.v;
            """
        )
        #expect(cycleResult.description == "2999")
        let outcome = context.collectCycles()
        #expect(outcome.reclaimed >= 2)
        let afterCollect = try context.evaluate(
            "[weakObj.deref() === undefined, weakClosure.deref() === undefined].join(',')"
        )
        #expect(afterCollect.description == "true,true")
    }
}
