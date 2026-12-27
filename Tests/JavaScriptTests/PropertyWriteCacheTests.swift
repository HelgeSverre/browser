import Testing

@testable import JavaScript

@Suite("Cached property writes")
struct PropertyWriteCacheTests {
    /// Defines `write(object, value)`, which assigns `x` at one site, and `warm(make)`, which uses it on
    /// new objects.
    private func context(after setup: String = "") throws -> JSContext {
        let context = JSContext()
        _ = try context.evaluate(
            """
            function write(object, value) { object.x = value; return object; }
            function strictWrite(object, value) { 'use strict'; object.x = value; return object; }
            function warm(make) { for (let i = 0; i < 5; i++) { write(make(), i); strictWrite(make(), i); } }
            function attempt(object, value) {
                try { return String(strictWrite(object, value).x); }
                catch (error) { return `${error.name}: ${error.message}`; }
            }
            \(setup)
            """
        )
        return context
    }

    @Test(
        "objects of one shape share what a site has learned",
        arguments: [
            "() => ({ x: 0 })",
            "() => ({ y: 0 })",
            "() => Object.create(parent)",
            "() => Object.create(accessor)",
            "() => Object.create(null)",
        ]
    )
    func oneShape(make: String) throws {
        let context = try context(
            after: """
                const parent = { x: 1 }, accessor = { set x(value) { this.y = value; } };
                const objects = () => Array.from({ length: 1000 }, \(make));
                function writeAll(objects) { for (let i = 0; i < 1000; i++) write(objects[i], i); }
                function sum(objects) {
                    let sum = 0;
                    for (const object of objects) sum += object.x ?? object.y;
                    return sum;
                }
                const first = objects(), second = objects();
                """
        )
        try context.evaluate("function other() {}")
        let baseline = try context.cacheMisses(in: "other()")
        #expect(try context.cacheMisses(in: "writeAll(first)") - baseline <= 4)
        #expect(try context.cacheMisses(in: "writeAll(second)") - baseline <= 0)
        #expect(try context.evaluate("sum(first) + sum(second)").description == "999000")
    }

    @Test(
        "a used site sees what a prototype does to the property that it adds",
        arguments: [
            ("Object.defineProperty(top, 'x', { set(value) { this.y = value; } })", "undefined,7"),
            ("Object.defineProperty(top, 'x', { value: 1, writable: false })", "read-only"),
            ("Object.defineProperty(top, 'x', { get: () => 2 })", "read-only"),
            ("top.x = 1", "7,undefined"),
            ("top.x = 1; warm(make); Object.freeze(top)", "read-only"),
            ("top.x = 1; warm(make); Object.defineProperty(top, 'x', { set() {} })", "undefined,undefined"),
            ("Object.setPrototypeOf(top, { set x(value) { this.y = value; } })", "undefined,7"),
            ("Object.setPrototypeOf(middle, null)", "7,undefined"),
            (
                "Object.setPrototypeOf(middle, new Proxy({}, { set(_, key, value) { return true; } }))",
                "undefined,undefined"
            ),
            ("Object.freeze(top)", "7,undefined"),
        ]
    )
    func changedPrototype(change: String, expected: String) throws {
        let context = try context(
            after: """
                const top = {}, middle = Object.create(top), make = () => Object.create(middle);
                warm(make);
                """
        )
        let result = try context.evaluate(
            """
            \(change);
            const own = (object) => [Object.getOwnPropertyDescriptor(object, 'x')?.value, object.y].map(String);
            const loose = own(write(make(), 7)).join();
            let strict;
            try { strict = own(strictWrite(make(), 7)).join(); } catch (error) { strict = error.message; }
            loose + '|' + strict;
            """
        )
        #expect(
            result.description
                == (expected == "read-only"
                    ? "undefined,undefined|cannot assign to read-only property 'x'"
                    : "\(expected)|\(expected)")
        )
    }

    @Test("objects that refuse a property are told apart from those of the same history")
    func integrity() throws {
        let context = try context(after: "warm(() => ({ y: 1 })); warm(() => ({ x: 1 }));")
        let result = try context.evaluate(
            """
            const frozen = Object.freeze({ x: 1 }), sealed = Object.seal({ x: 1 });
            const closed = Object.preventExtensions({ y: 1 }), open = { y: 1 };
            const setter = { y: 1, set x(value) { this.y = value; } };
            const child = Object.freeze(Object.create(setter));
            const out = [frozen, sealed, closed, open].map((object) => attempt(object, 5));
            strictWrite(child, 6);
            for (const object of [frozen, closed]) out.push(String(write(object, 5).x));
            Object.preventExtensions(open);
            open.x = 8;
            delete open.x;
            out.push(attempt(open, 9), setter.y, child.y);
            out.join('|');
            """
        )
        let refusal = "TypeError: cannot assign to read-only property 'x'"
        #expect(
            result.description == "\(refusal)|5|\(refusal)|5|1|undefined|\(refusal)|1|1"
        )
    }

    @Test("a site keeps the shape that its property leads to while pruning frees others")
    func prunedShapes() throws {
        let context = try context(after: "function add() { return write({ y: 1 }, 2).x; }")
        let prune = JSNativeFunction(hostFunction: "prune", length: 0) { _ in
            context.interpreter.realm.shapes.prune()
            return .undefined
        }
        context.setGlobal("prune", value: .object(prune))
        let result = try context.evaluate(
            """
            let sum = 0;
            for (let i = 0; i < 20; i++) {
                sum += add() + add();
                ({})['temporary' + i] = i;
                prune();
            }
            sum;
            """
        )
        #expect(result.description == "80")
        let baseline = try context.cacheMisses(in: "0")
        _ = try context.evaluate("add()")
        #expect(try context.cacheMisses(in: "for (let i = 0; i < 100; i++) add()") - baseline <= 1)
    }

    @Test("length is assigned where the object keeps it")
    func length() throws {
        let result = try JSContext().evaluate(
            """
            'use strict';
            function write(object, value) {
                try { object.length = value; } catch (error) { return error.name; }
                return object.length;
            }
            const fixed = Object.defineProperty([1, 2, 3], 'length', { writable: false });
            const out = [];
            for (let i = 0; i < 3; i++) {
                out.push(
                    write({}, 9), write([1, 2, 3], 1), write(Object.create([]), 4), write(fixed, 1),
                    write(Object.create(fixed), 1), write(new String('ab'), 1),
                    write(Object.create(new String('ab')), 1), write(function (a) {}, 7), write([], -1),
                );
            }
            out.join();
            """
        )
        let round = "9,1,4,TypeError,TypeError,TypeError,TypeError,TypeError,RangeError"
        #expect(result.description == "\(round),\(round),\(round)")
    }

    @Test("a name that is a number is never cached, because some objects compute it")
    func canonicalNumbers() throws {
        let result = try JSContext().evaluate(
            """
            const infinite = (object) => { object.Infinity = 1; return Object.hasOwn(object, 'Infinity'); };
            const first = (object) => { object['0'] = 7; return object[0]; };
            const make = [() => ({}), () => [], () => new Uint8Array(1), () => Object.create(new Uint8Array(1))];
            const out = [];
            for (let i = 0; i < 3; i++) {
                for (const object of make) out.push(infinite(object()), first(object()));
            }
            out.join();
            """
        )
        let round = "true,7,true,7,false,7,false,7"
        #expect(result.description == "\(round),\(round),\(round)")
    }

    @Test("objects of another realm gain properties at a site that this realm has used")
    func otherRealm() throws {
        let other = JSContext()
        let context = try context(after: "warm(() => ({ y: 1 }))")
        for round in 0..<3 {
            let foreign = try other.evaluate("({ y: 1 })")
            context.setGlobal("foreign", value: foreign)
            #expect(try context.evaluate("write(foreign, \(round)).x").description == "\(round)")
            other.setGlobal("foreign", value: foreign)
            other.interpreter.realm.shapes.prune()
            #expect(
                try other.evaluate("({ y: 1, x: 0 }); JSON.stringify(foreign)").description
                    == #"{"y":1,"x":\#(round)}"#
            )
        }
    }

    @Test("assignments reach the host, and values it created before are replaced")
    func hostObjects() throws {
        let context = try context()
        let prototype = context.interpreter.objectPrototype
        var received: [String] = []
        let host = context.makeHostObject(prototype: prototype)
        host.defineAccessor("x", getter: { .null }, setter: { received.append($0.description) })
        let named = context.makeHostObject(prototype: prototype)
        named.defineNamedProperties(
            keys: { [] },
            value: { _ in nil },
            set: { name, value in received.append("\(name)=\(value.description)") },
            remove: { _ in }
        )
        let lazy = context.makeHostObject(prototype: prototype)
        lazy.defineLazyProperties(schema: JSLazyPropertySchema(["x"])) { _ in
            JSProperty(slot: .data(.string("lazy")))
        }
        for (name, object) in [("host", host), ("named", named), ("lazy", lazy)] {
            context.setGlobal(name, value: .object(object))
        }
        let result = try context.evaluate(
            "for (let i = 0; i < 3; i++) { write(host, i); write(named, i); write(lazy, i); } lazy.x;"
        )
        #expect(result.description == "2")
        #expect(received == ["0", "x=0", "1", "x=1", "2", "x=2"])
    }

    @Test("a site keeps working when it assigns more shapes than its cache holds")
    func manyShapes() throws {
        let context = try context(
            after: "const make = Array.from({ length: 40 }, (_, i) => () => ({ ['k' + i]: 0 }));"
        )
        let result = try context.evaluate(
            """
            let wrong = 0;
            for (let round = 0; round < 30; round++) {
                for (let i = 0; i < 40; i++) {
                    const object = write(make[i](), i);
                    write(object, object.x + round);
                    if (Object.keys(object).join() !== `k${i},x` || object.x !== i + round) wrong++;
                }
            }
            wrong;
            """
        )
        #expect(result.description == "0")
    }

    @Test("compound assignments and updates read and write the same property")
    func compound() throws {
        let result = try JSContext().evaluate(
            """
            const add = (object) => { object.n += 2; object.n++; object.n &&= object.n * 2; return object.n; };
            const accessor = { get n() { return this.m; }, set n(value) { this.m = value; } };
            const out = [];
            for (let i = 0; i < 3; i++) {
                out.push(add({ n: i }), add(Object.create({ n: i })), add(Object.assign(Object.create(accessor), { m: i })));
            }
            out.push(add(Object.freeze({ n: 1 })));
            out.join();
            """
        )
        #expect(result.description == "6,6,6,8,8,8,10,10,10,1")
    }

    @Test("cached setters pass one argument, propagate throws, and re-check shape and prototype changes")
    func setterEdgeCases() throws {
        let context = JSContext()
        let result = try context.evaluate(
            """
            'use strict';
            let seenArgs = [];
            let shouldThrow = false;
            const target = {
                n: 0,
                set x(value) {
                    seenArgs.push([this === target, arguments.length, value]);
                    if (shouldThrow) throw new RangeError('boom');
                    this.n = value;
                },
            };
            function assign(o, v) { o.x = v; }
            assign(target, 1);
            assign(target, 2);
            shouldThrow = true;
            let caught = '';
            try { assign(target, 3); } catch (error) { caught = error.name + ':' + error.message; }
            shouldThrow = false;
            assign(target, 4);

            // Setter mutates receiver shape and prototype chain.
            const proto = {
                set x(value) {
                    this.extra = value;
                    if (value === 10) Object.defineProperty(this, 'x', { value: 99, writable: true, configurable: true });
                },
            };
            const child = Object.create(proto);
            assign(child, 5);
            assign(child, 10);
            assign(child, 20);

            // Replacing setter with getter-only must throw in strict mode; replacing with data stores directly.
            const swapped = { set x(v) { this.m = v; } };
            assign(swapped, 7);
            Object.defineProperty(swapped, 'x', { get() { return 1; }, set: undefined, configurable: true });
            let getterOnlyErr = '';
            try { assign(swapped, 8); } catch (error) { getterOnlyErr = error.name; }
            Object.defineProperty(swapped, 'x', { value: 0, writable: true, configurable: true });
            assign(swapped, 12);

            // Proxy writes skip the write cache and reach the set trap.
            let proxyWrites = 0;
            const proxy = new Proxy({ x: 0 }, { set(t, k, v) { proxyWrites++; t[k] = v; return true; } });
            assign(proxy, 1);
            assign(proxy, 2);

            [
                seenArgs.map((entry) => entry.join(',')).join(';'),
                target.n,
                caught,
                child.extra,
                child.x,
                swapped.m,
                getterOnlyErr,
                swapped.x,
                proxyWrites,
                proxy.x,
            ].join('|');
            """
        )
        #expect(
            result.description
                == "true,1,1;true,1,2;true,1,3;true,1,4|4|RangeError:boom|10|20|7|TypeError|12|2|2"
        )
    }
}
