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
}
