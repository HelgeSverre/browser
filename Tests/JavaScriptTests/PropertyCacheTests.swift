import Testing

@testable import JavaScript

extension JSContext {
    /// The property lookups that no cache answered while a script ran.
    func cacheMisses(in source: String) throws -> Int {
        let state = interpreter.executionState
        let before = state.pointee.cacheMisses
        _ = try evaluate(source)
        return state.pointee.cacheMisses - before
    }
}

@Suite("Cached property reads")
struct PropertyCacheTests {
    /// Defines `read(object)`, which reads one name at one site, and `warm(object)`, which repeats it.
    private func context(reading name: String = "x", after setup: String) throws -> JSContext {
        let context = JSContext()
        _ = try context.evaluate(
            """
            function read(object) { return object.\(name); }
            function warm(object) { for (let i = 0; i < 5; i++) read(object); }
            \(setup)
            """
        )
        return context
    }

    @Test(
        "objects of one shape share what a site has learned",
        arguments: [
            "() => ({ x: 1 })",
            "() => Object.create(parent)",
            "() => Object.create(accessor)",
            "() => Object.create(empty)",
        ]
    )
    func oneShape(make: String) throws {
        let context = try context(
            after: """
                const parent = { x: 1 }, accessor = { get x() { return 1; } }, empty = Object.create(null);
                const objects = Array.from({ length: 1000 }, \(make));
                function readAll() { for (let i = 0; i < 1000; i++) read(objects[i]); }
                """
        )
        try context.evaluate("function other() {}")
        let baseline = try context.cacheMisses(in: "other()")
        #expect(try context.cacheMisses(in: "readAll()") - baseline <= 2)
        #expect(try context.cacheMisses(in: "readAll()") - baseline <= 0)
    }

    @Test(
        "a used site sees every change that affects its property",
        arguments: [
            ("object.x = 2", "2"),
            ("delete object.x", "1"),
            ("delete object.x; delete parent.x", "undefined"),
            ("Object.defineProperty(object, 'x', { get() { return this.y; } })", "own"),
            ("Object.setPrototypeOf(object, { x: 3 }); delete object.x", "3"),
        ]
    )
    func ownChanges(change: String, expected: String) throws {
        let context = try context(
            after:
                "const parent = { x: 1 }, object = Object.assign(Object.create(parent), { x: 0, y: 'own' })"
        )
        #expect(try context.evaluate("warm(object); \(change); String(read(object))").description == expected)
    }

    @Test(
        "a used site sees every change along the prototype chain",
        arguments: [
            ("top.x = 2", "2"),
            ("object.x = 2", "2"),
            ("middle.x = 2", "2"),
            ("delete top.x", "undefined"),
            ("delete top.x; Object.prototype.x = 5", "5"),
            ("Object.defineProperty(top, 'x', { get() { return this.y; } })", "own"),
            ("Object.setPrototypeOf(middle, { x: 3 })", "3"),
            ("Object.setPrototypeOf(middle, null)", "undefined"),
            ("Object.setPrototypeOf(middle, new Proxy({}, { get: () => 'trap' }))", "trap"),
        ]
    )
    func inheritedChanges(change: String, expected: String) throws {
        let context = try context(
            after: """
                const top = { x: 1 }, middle = Object.create(top), object = Object.create(middle);
                object.y = 'own';
                """
        )
        #expect(try context.evaluate("warm(object); \(change); String(read(object))").description == expected)
    }

    @Test("a site that found nothing sees a property that appears later")
    func absentBecomesPresent() throws {
        let context = try context(after: "const object = { y: 1 }")
        let result = try context.evaluate(
            """
            warm(object);
            const out = [read(object)];
            Object.prototype.x = 'late';
            out.push(read(object));
            delete Object.prototype.x;
            out.push(read(object));
            Object.defineProperty(Object.prototype, 'x', { get() { return this.y; }, configurable: true });
            out.push(read(object), read(7));
            out.map(String).join();
            """
        )
        #expect(result.description == "undefined,late,undefined,1,undefined")
    }

    @Test("a site that reads length works for objects that compute it and objects that do not")
    func lengthOfDifferentObjects() throws {
        let context = try context(reading: "length", after: "")
        let result = try context.evaluate(
            """
            const array = [1, 2], text = new String('ab');
            const objects = [
                {}, [], array, Object.create(array), Object.create([]), Object.create(text), text, 'abc',
                { length: 9 }, function (a, b) {}, new Uint8Array(4), (function () { return arguments; })(1),
                5, new Proxy([1, 2, 3], {}),
            ];
            const out = [];
            for (let round = 0; round < 3; round++) {
                out.push(objects.map((object) => String(read(object))).join());
                if (round === 1) array.push(3);
            }
            out.join('|');
            """
        )
        let ends = "0,2,2,3,9,2,4,1,undefined,3"
        #expect(
            result.description
                == "undefined,0,2,2,\(ends)|undefined,0,2,2,\(ends)|undefined,0,3,3,\(ends)"
        )
    }

    @Test("primitive values read what their prototypes have now")
    func primitives() throws {
        let context = try context(after: "")
        let result = try context.evaluate(
            """
            const values = ['text', 5, true, 10n, Symbol('s')];
            const readAll = () => values.map((value) => String(read(value))).join();
            const out = [];
            const step = () => { readAll(); out.push(readAll()); };
            step();
            Number.prototype.x = 'number';
            Object.prototype.x = 'object';
            step();
            Object.defineProperty(String.prototype, 'x', { get() { 'use strict'; return typeof this; } });
            step();
            out.join('|');
            """
        )
        #expect(
            result.description
                == "undefined,undefined,undefined,undefined,undefined|object,number,object,object,object"
                + "|string,number,object,object,object"
        )
    }

    @Test("a name that is a number is never cached, because some objects compute it")
    func canonicalNumbers() throws {
        let result = try JSContext().evaluate(
            """
            const infinite = (object) => object.Infinity, first = (object) => object['0'];
            Object.prototype.Infinity = 'inherited';
            const objects = [{ 0: 'a' }, ['b'], 'c', new Uint8Array([4]), Object.create(new Uint8Array([5]))];
            const out = [];
            for (let i = 0; i < 3; i++) out.push(...objects.map(infinite), ...objects.map(first));
            out.map(String).join();
            """
        )
        let round = "inherited,inherited,inherited,undefined,undefined,a,b,c,4,5"
        #expect(result.description == "\(round),\(round),\(round)")
    }

    @Test("properties that the host supplies are read anew, and those it adds are found")
    func hostObjects() throws {
        let context = try context(after: "")
        let prototype = context.interpreter.objectPrototype
        let host = context.makeHostObject(prototype: prototype)
        var current = 0.0
        host.defineAccessor("x", getter: { .number(current) })
        let late = context.makeHostObject(prototype: prototype)
        late.defineOwn("other", JSProperty(slot: .data(.null)))
        context.setGlobal("host", value: .object(host))
        context.setGlobal("late", value: .object(late))
        #expect(
            try context.evaluate("warm(host); warm(late); `${read(host)},${read(late)}`").description
                == "0,undefined"
        )

        current = 1
        late.defineLazyProperties(schema: JSLazyPropertySchema(["x"])) { _ in
            JSProperty(slot: .data(.string("lazy")))
        }
        #expect(try context.evaluate("`${read(host)},${read(late)}`").description == "1,lazy")

        context.setGlobal("host", value: .object(late))
        late["x"] = .string("set")
        #expect(try context.evaluate("`${read(host)},${read(late)}`").description == "set,set")
        late.defineLiveProperties(keys: { ["x"] }, value: { $0 == "x" ? .string("live") : nil })
        late.removeOwn("x")
        #expect(try context.evaluate("read(late)").description == "live")
    }

    @Test("a site keeps working when it reads more shapes than its cache holds")
    func manyShapes() throws {
        let context = try context(
            after: """
                const objects = Array.from({ length: 40 }, (_, i) => ({ ['k' + i]: 0, x: i }));
                const children = objects.map((object) => Object.create(object));
                """
        )
        let result = try context.evaluate(
            """
            let wrong = 0;
            for (let round = 0; round < 30; round++) {
                for (let i = 0; i < 40; i++) {
                    if (read(objects[i]) !== i + round || read(children[i]) !== i + round) wrong++;
                    objects[i].x++;
                }
            }
            wrong;
            """
        )
        #expect(result.description == "0")
    }

    @Test("pruning unused shapes does not empty the cache of a site")
    func prunedShapes() throws {
        let context = try context(after: "const object = { x: 1 }; warm(object);")
        let baseline = try context.cacheMisses(in: "0")
        for _ in 0..<10 { context.interpreter.realm.shapes.prune() }
        #expect(try context.cacheMisses(in: "warm(object)") - baseline <= 1)
    }

    @Test("a global name is cached again after the global object has changed often")
    func changingGlobalObject() throws {
        let context = JSContext()
        _ = try context.evaluate(
            """
            globalThis.counter = 1;
            function readGlobal() { let sum = 0; for (let i = 0; i < 100; i++) sum += counter; return sum; }
            readGlobal();
            for (let i = 0; i < 300; i++) { globalThis['added' + i] = i; readGlobal(); }
            """
        )
        _ = try context.evaluate("readGlobal()")
        #expect(try context.cacheMisses(in: "readGlobal()") <= 2)
        #expect(try context.evaluate("counter = 2; readGlobal()").description == "200")
        #expect(
            try context.evaluate(
                "Object.defineProperty(globalThis, 'counter', { get: () => 3 }); readGlobal()"
            ).description == "300"
        )
    }

    @Test(
        "a deleted or shadowed global name is resolved again",
        arguments: ["value", "valueWithMoreThanSixteenCharacters"]
    )
    func deletedGlobal(name: String) throws {
        let context = JSContext()
        _ = try context.evaluate(
            "globalThis.\(name) = 1; function readValue() { return typeof \(name) + \(name); }"
        )
        #expect(try context.evaluate("readValue(); readValue()").description == "number1")
        let deleted = "delete globalThis.\(name); try { readValue(); } catch (error) { error.name; }"
        #expect(try context.evaluate(deleted).description == "ReferenceError")
        #expect(try context.evaluate("globalThis.\(name) = 'a'; readValue()").description == "stringa")
        #expect(try context.evaluate("let \(name) = true; readValue()").description == "booleantrue")
    }

    @Test("replaced iteration and matching methods are used")
    func replacedIntrinsics() throws {
        let result = try JSContext().evaluate(
            """
            const out = [];
            const spread = () => { const [first] = [1, 2]; return first; };
            const match = () => String('ab'.replace(/a/, '-'));
            out.push(spread(), spread(), match(), match());
            const iterator = Object.getPrototypeOf([][Symbol.iterator]());
            const next = iterator.next;
            iterator.next = function () { return { value: 'next', done: false }; };
            out.push(spread());
            iterator.next = next;
            Array.prototype[Symbol.iterator] = function* () { yield 'iterator'; };
            out.push(spread());
            RegExp.prototype.exec = () => null;
            out.push(match());
            class Base {}
            const make = () => Object.getPrototypeOf(new Made());
            function Made() {}
            const before = make();
            Made.prototype = Base.prototype;
            out.push(before === Base.prototype, make() === Base.prototype);
            out.join();
            """
        )
        #expect(result.description == "1,1,-b,-b,next,iterator,ab,false,true")
    }
}
