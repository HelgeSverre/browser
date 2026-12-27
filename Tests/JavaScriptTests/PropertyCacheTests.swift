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

    @Test(
        "own accessor getters are cached, handle redefinition/conversion, and preserve exception and receiver semantics"
    )
    func ownGetterCachingAndInvalidation() throws {
        let context = JSContext()
        _ = try context.evaluate(
            """
            let backing = 10;
            const proto = { x: 99 };
            const exportsObj = Object.create(proto);
            Object.defineProperty(exportsObj, 'x', {
                get() { return backing; },
                configurable: true,
                enumerable: true,
            });
            function readExport(o) { return o.x; }
            function readMany(o) {
                let sum = 0;
                for (let i = 0; i < 500; i++) sum += readExport(o);
                return sum;
            }
            readMany(exportsObj);
            """
        )
        #expect(try context.cacheMisses(in: "readMany(exportsObj)") <= 1)
        #expect(try context.evaluate("backing = 20; readExport(exportsObj)").description == "20")

        // Redefine getter to a new function, convert to data property, convert back, then delete to prototype.
        let transitions = try context.evaluate(
            """
            const out = [];
            Object.defineProperty(exportsObj, 'x', {
                get() { let doubled = backing * 2; return doubled; },
                configurable: true,
            });
            out.push(readExport(exportsObj), readExport(exportsObj));
            Object.defineProperty(exportsObj, 'x', { value: 77, writable: true, configurable: true });
            out.push(readExport(exportsObj), readExport(exportsObj));
            Object.defineProperty(exportsObj, 'x', {
                get() { return this.extra ?? 5; },
                configurable: true,
            });
            exportsObj.extra = 88;
            out.push(readExport(exportsObj));
            delete exportsObj.x;
            out.push(readExport(exportsObj));
            out.join();
            """
        )
        #expect(transitions.description == "40,40,77,77,88,99")

        // Setter-only accessor, throwing getter, recursive getter, destination aliasing receiver, async/generator getters, direct getters.
        let edgeCases = try context.evaluate(
            """
            const setterOnly = {};
            Object.defineProperty(setterOnly, 'v', { set(_) {}, configurable: true });
            function readOverObject(o) {
                let dst = { keep: true };
                for (let i = 0; i < 4; i++) dst = o.v;
                return String(dst);
            }

            let calls = 0;
            const failing = {};
            Object.defineProperty(failing, 'v', {
                get() { calls++; if (calls > 2) throw new RangeError('boom'); return calls; },
                configurable: true,
            });
            function readCatching(o) {
                try { return String(o.v); } catch (e) { return e.name + ':' + e.message; }
            }

            const chain = {
                depth: 3,
                get next() { return this.depth > 0 ? { depth: this.depth - 1, get next() { return null; } } : null; }
            };
            function aliasStep(x) { x = x.next; return x === null ? 'null' : String(x.depth); }

            const asyncAndGen = {
                get a() { return (async () => 41)(); },
                get g() { return (function* () { yield 7; })(); },
            };
            const map = new Map([['a', 1], ['b', 2]]), set = new Set([1, 2, 3]), ta = new Uint8Array(5);
            function directSizes() {
                let s = 0;
                for (let i = 0; i < 10; i++) s += map.size + set.size + ta.length;
                return s;
            }

            [
                readOverObject(setterOnly),
                readCatching(failing), readCatching(failing), readCatching(failing),
                aliasStep(chain), aliasStep(chain),
                asyncAndGen.g.next().value,
                directSizes(),
            ].join('|');
            """
        )
        #expect(edgeCases.description == "undefined|1|2|RangeError:boom|2|2|7|100")
    }

    @Test("absent property reads are cached inline and invalidated by receiver or prototype mutation")
    func absentPropertyCachingAndInvalidation() throws {
        let context = JSContext()
        _ = try context.evaluate(
            """
            const proto = { y: 1 };
            const obj = Object.create(proto);
            obj.a = 10;
            function readMissing(o) {
                let dst = { nonPlain: true };
                dst = o.missing;
                return dst;
            }
            function readMany(o) {
                let count = 0;
                for (let i = 0; i < 400; i++) if (readMissing(o) === undefined) count++;
                return count;
            }
            readMany(obj);
            """
        )
        #expect(try context.cacheMisses(in: "readMany(obj)") <= 1)
        let result = try context.evaluate(
            """
            const out = [String(readMissing(obj))];
            proto.missing = 'onProto';
            out.push(String(readMissing(obj)));
            delete proto.missing;
            out.push(String(readMissing(obj)));
            obj.missing = 'onReceiver';
            out.push(String(readMissing(obj)));
            delete obj.missing;
            Object.setPrototypeOf(obj, { missing: 'swappedProto' });
            out.push(String(readMissing(obj)));
            Object.setPrototypeOf(obj, proto);
            Object.prototype.missing = 'onObjectProto';
            out.push(String(readMissing(obj)));
            delete Object.prototype.missing;
            out.push(String(readMissing(obj)));
            out.join(',');
            """
        )
        #expect(
            result.description
                == "undefined,onProto,undefined,onReceiver,swappedProto,onObjectProto,undefined"
        )
    }

    @Test(
        "polymorphic 2nd–4th shapes and fused method calls stay cached and invalidate on prototype mutation"
    )
    func polymorphicShapesAndFusedMethodCalls() throws {
        let context = JSContext()
        _ = try context.evaluate(
            """
            class A { constructor(v) { this.v = v; } compute(x, y) { return this.v + x + y; } }
            class B { constructor(v) { this.a = 1; this.v = v; } compute(x, y) { return this.v * 2 + x - y; } }
            class C { constructor(v) { this.b = 2; this.a = 1; this.v = v; } compute(x, y) { return this.v + x * y; } }
            class D { constructor(v) { this.c = 3; this.b = 2; this.a = 1; this.v = v; } compute(x, y) { return this.v - x + y; } }
            const items = [new A(10), new B(10), new C(10), new D(10)];
            function runPoly(list, rounds) {
                let sum = 0;
                const x = 3, y = 4;
                for (let round = 0; round < rounds; round++) {
                    for (let i = 0; i < 4; i++) {
                        const item = list[i];
                        sum += item.v + item.compute(x, y);
                    }
                }
                return sum;
            }
            runPoly(items, 5);
            """
        )
        let small = try context.cacheMisses(in: "runPoly(items, 1)")
        let large = try context.cacheMisses(in: "runPoly(items, 50)")
        #expect(large == small)
        // Each round: v sum = 40; compute sums = (10+3+4) + (20+3-4) + (10+12) + (10-3+4) = 17+19+22+11 = 69; total per round = 109; 50 rounds = 5450.
        #expect(try context.evaluate("runPoly(items, 50)").description == "5450")

        // Mutate prototype of 3rd shape, convert 4th method to getter returning a function, and verify error paths.
        let mutated = try context.evaluate(
            """
            C.prototype.compute = function (x, y) { return this.v + 100 + x + y; };
            Object.defineProperty(D.prototype, 'compute', {
                get() { return function (x, y) { return this.v + 200 + x + y; }; },
                configurable: true,
            });
            const afterMutation = items.map(o => o.compute(1, 2)).join(',');

            function tdzOrderCheck(target) {
                try {
                    target.method(later);
                    return 'ok';
                } catch (e) {
                    return e.name;
                }
                let later = 1;
            }

            class GenHost {
                *gen(x) { yield x + 1; yield x + 2; }
                fail() { throw new Error('methodFail'); }
            }
            const gh = new GenHost();
            const genVals = [...gh.gen(5)].join(',');
            let caught = '';
            try { gh.fail(); } catch (e) { caught = e.message; }

            let strSum = 0;
            for (let i = 0; i < 20; i++) strSum += 'abcdef'.slice(1, 4).length + 'abcdef'.indexOf('cd');

            const arr = [];
            for (let i = 0; i < 5; i++) arr[arr.length] = i * 2;

            [
                afterMutation,
                tdzOrderCheck(null),
                genVals,
                caught,
                strSum,
                arr.join(','),
            ].join('|');
            """
        )
        #expect(mutated.description == "13,19,113,213|TypeError|6,7|methodFail|100|0,2,4,6,8")
    }

    @Test("ES module live imports and namespace getters cache fixed slots with live updates and TDZ checks")
    func esModuleLiveImportsAndNamespaceGetters() throws {
        let context = JSContext()
        let leaf = try context.parseModule(
            """
            import { checkDuringTDZ } from 'entry';
            export const tdzObserved = checkDuringTDZ();
            export let counter = 1;
            export let aVeryLongExportedBindingName = 10;
            export function bump(delta) {
                counter += delta;
                aVeryLongExportedBindingName += delta * 2;
                return counter;
            }
            """,
            sourceName: "leaf.js",
            importMeta: JSObject()
        )
        let middle = try context.parseModule(
            """
            export { counter, aVeryLongExportedBindingName, bump, tdzObserved } from 'leaf';
            """,
            sourceName: "middle.js",
            importMeta: JSObject()
        )
        let entry = try context.parseModule(
            """
            import { counter, aVeryLongExportedBindingName, bump, tdzObserved } from 'middle';
            import * as ns from 'middle';

            export function checkDuringTDZ() {
                let namedErr = 'none', longErr = 'none', typeofErr = 'none', nsErr = 'none';
                try { void counter; } catch (e) { namedErr = e.name; }
                try { void aVeryLongExportedBindingName; } catch (e) { longErr = e.name; }
                try { void (typeof counter); } catch (e) { typeofErr = e.name; }
                try { void ns.counter; } catch (e) { nsErr = e.name; }
                return [namedErr, longErr, typeofErr, nsErr].join(',');
            }

            globalThis.readNamedLoop = () => {
                let s = 0;
                for (let i = 0; i < 200; i++) s += counter + aVeryLongExportedBindingName;
                return s;
            };
            globalThis.readNamespaceLoop = (n = 200) => {
                let s = 0;
                for (let i = 0; i < n; i++) s += ns.counter + ns.aVeryLongExportedBindingName;
                return s;
            };
            globalThis.readLiveAndBump = () => {
                const before = [counter, aVeryLongExportedBindingName, ns.counter, ns.aVeryLongExportedBindingName, typeof counter];
                bump(5);
                const after = [counter, aVeryLongExportedBindingName, ns.counter, ns.aVeryLongExportedBindingName];
                return before.join(',') + '|' + after.join(',');
            };
            globalThis.tdzResult = tdzObserved;
            """,
            sourceName: "entry.js",
            importMeta: JSObject()
        )
        let graph = try context.makeModuleGraph(records: ["leaf": leaf, "middle": middle, "entry": entry]) {
            $1
        }
        _ = try graph.evaluate("entry")

        #expect(
            try context.evaluate("tdzResult").description
                == "ReferenceError,ReferenceError,ReferenceError,ReferenceError"
        )
        #expect(try context.evaluate("readNamedLoop()").description == "2200")
        #expect(try context.evaluate("readNamespaceLoop()").description == "2200")
        let smallNs = try context.cacheMisses(in: "readNamespaceLoop(1)")
        let largeNs = try context.cacheMisses(in: "readNamespaceLoop(200)")
        #expect(largeNs == smallNs)
        #expect(
            try context.evaluate("readLiveAndBump()").description
                == "1,10,1,10,number|6,20,6,20"
        )
        #expect(try context.evaluate("readNamedLoop()").description == "5200")
        #expect(try context.evaluate("readNamespaceLoop()").description == "5200")
    }
}
