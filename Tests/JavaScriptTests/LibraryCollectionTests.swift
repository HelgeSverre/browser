import Testing

@testable import JavaScript

@Suite("Array, Map, Set, weak collection and typed array functions")
struct LibraryCollectionTests {
    /// Evaluates scripts that return true, each in a realm of its own.
    private func check(_ scripts: [String]) throws {
        for script in scripts {
            #expect(try JSContext().evaluate("'use strict';" + script).description == "true", "\(script)")
        }
    }

    @Test("array functions see holes, inherited elements and frozen arrays")
    func unusualArrays() throws {
        try check([
            """
            Array.prototype[1] = "inherited";
            const holes = [0, , 2], copy = holes.slice(), joined = [holes, [, 4]].flat();
            const result = copy.hasOwnProperty(1) && holes.indexOf("inherited") === 1
                && joined.join() === "0,inherited,2,4" && holes.with(0, 9)[1] === "inherited";
            delete Array.prototype[1];
            result
            """,
            """
            const holes = [3, , 1];
            holes.concat([,]).length === 4 && !(1 in holes.concat([])) && holes.includes(undefined)
                && holes.indexOf(undefined) === -1 && 1 in holes.toReversed() && !(1 in holes.reverse())
            """,
            """
            const frozen = Object.freeze([2, 1]);
            const failures = [a => a.push(1), a => a.sort(), a => a.reverse(), a => a.fill(0), a => a.splice(0, 1)]
                .filter(f => { try { f(frozen); } catch (e) { return e instanceof TypeError; } });
            failures.length === 5 && frozen.join() === "2,1" && frozen.toSorted().join() === "1,2"
            """,
            """
            const values = [1, 2, 3, 4];
            const start = { valueOf() { values.length = 2; return 0; } };
            const copy = values.slice(start);
            copy.length === 4 && !(2 in copy) && copy[1] === 2
            """,
        ])
    }

    @Test("copies of arrays use the species and the spreadable symbol of the moment")
    func species() throws {
        try check([
            """
            class List extends Array {}
            const list = List.from([1, 2, 3]);
            list.slice(1) instanceof List && list.map(x => x) instanceof List && list.concat(4) instanceof List
                && !(list.toSorted() instanceof List) && !(list.with(0, 1) instanceof List)
            """,
            """
            const before = [1, 2].slice(1).length;
            Object.defineProperty(Array, Symbol.species, { value: function () { return { made: true }; } });
            const made = [1, 2].slice(1);
            before === 1 && made.made && made[0] === 2 && made.length === 1
            """,
            """
            const values = [1, 2];
            const before = [0].concat(values).length;
            Array.prototype[Symbol.isConcatSpreadable] = false;
            before === 3 && [0].concat(values).length === 2
            """,
        ])
    }

    @Test("sorting is stable, puts undefined last and keeps the array when the comparator throws")
    func sorting() throws {
        try check([
            """
            const items = Array.from({ length: 200 }, (_, i) => ({ key: i * 7 % 10, i }));
            items.sort((a, b) => a.key - b.key).every((x, i, all) =>
                !i || all[i - 1].key < x.key || all[i - 1].key === x.key && all[i - 1].i < x.i)
            """,
            """
            const sorted = [3, undefined, 20, "b", , 1, "a\\u00e9", "a"].sort();
            sorted.slice(0, 6).join() === "1,20,3,a,a\\u00e9,b" && sorted[6] === undefined && !(7 in sorted)
            """,
            """
            const values = [3, 1, 2, 5, 4]; let calls = 0;
            try { values.sort((a, b) => { if (++calls === 3) throw "stop"; return a - b; }); } catch {}
            calls === 3 && values.join() === "3,1,2,5,4"
            """,
            """
            const values = [3, 1, 2];
            values.sort((a, b) => { values.length = 0; return a - b; });
            values.join() === "1,2,3"
            """,
            """
            const orig = [4, undefined, 2, 1, 3];
            const copy = orig.toSorted((a, b) => a - b);
            let threw = false;
            try { orig.toSorted((a, b) => { if (a === 1) throw "stop"; return a - b; }); } catch (e) { threw = e === "stop"; }
            orig.join() === "4,,2,1,3" && copy.slice(0, 4).join() === "1,2,3,4" && copy[4] === undefined && threw
            """,
            """
            const dense = [3, 1, 2, 4];
            dense.findLast(x => x > 1) === 4 && dense.findLastIndex(x => x === 2) === 2
                && [1, , 3].findLastIndex(x => x === undefined) === 1
                && dense.findLast((x, i) => { if (i === 3) dense.length = 2; return x === 2; }) === undefined
            """,
        ])
    }

    @Test("loops over a Map or Set visit entries that are added and skip those that are removed")
    func changesDuringIteration() throws {
        try check([
            """
            const map = new Map([[1, "a"], [2, "b"], [3, "c"]]), seen = [];
            for (const [key, value] of map) {
                seen.push(key + value);
                if (key === 1) { map.delete(2); map.set(4, "d"); map.delete(1); map.set(1, "e"); }
                if (value === "e") map.delete(1);
            }
            seen.join() === "1a,3c,4d,1e" && map.size === 2
            """,
            """
            const set = new Set([1, 2, 3]), seen = [];
            set.forEach(value => { seen.push(value); if (value === 1) { set.clear(); set.add(7); } });
            seen.join() === "1,7"
            """,
            """
            const set = new Set([1]); let count = 0;
            for (const value of set) { if (++count === 100) break; set.delete(value); set.add(value + 1); }
            count === 100 && set.size === 1 && set.has(100)
            """,
            """
            const next = Object.getPrototypeOf(new Set().values()), original = next.next, seen = [];
            for (const value of new Set([1, 2])) seen.push(value);
            next.next = function () { const r = original.call(this); if (!r.done) r.value *= 10; return r; };
            for (const value of new Set([1, 2])) seen.push(value);
            seen.push(...new Set([3]));
            seen.join() === "1,2,10,20,30"
            """,
        ])
    }

    @Test("keys of a Map are the same value under SameValueZero, whatever holds their text")
    func keys() throws {
        try check([
            """
            const long = "a key of more than sixteen characters", map = new Map();
            map.set(NaN, 1).set(-0, 2).set(long, 3).set(10n ** 30n, 4).set("1", 5).set(1, 6);
            map.get(0 / 0) === 1 && map.get(0) === 2 && Object.is([...map.keys()][1], 0)
                && map.get(long.slice(0, 5) + long.slice(5)) === 3 && map.get(10n ** 29n * 10n) === 4
                && map.get("1") === 5 && map.get(1) === 6 && map.size === 6
            """
        ])
    }

    @Test("Set methods take any object with a size, has and keys, and keep the order of the receiver")
    func setMethods() throws {
        try check([
            """
            const a = new Set([1, 2, 3, 4]), b = new Set([5, 4, 2]);
            const text = set => [...set].join();
            text(a.union(b)) === "1,2,3,4,5" && text(a.difference(b)) === "1,3"
                && text(a.symmetricDifference(b)) === "1,3,5" && a.isDisjointFrom(new Set([9]))
                && text(a.intersection(new Set([9, 4, 1, 8, 7]))) === "1,4" && !a.isSubsetOf(b)
                && new Set([2]).isSubsetOf(b) && a.isSupersetOf(new Set())
            """,
            """
            const log = [], like = {
                get size() { log.push("size"); return 1; },
                get has() { log.push("has"); return key => key === 2; },
                get keys() { log.push("keys"); return () => [2].values(); }
            };
            const joined = new Set([1, 2]).intersection(like);
            joined.size === 1 && joined.has(2) && log.join() === "size,has,keys"
            """,
            """
            const set = new Set([1, 2, 3]), other = new Set([1, 2, 3]);
            other.has = key => { set.delete(3); return key < 3; };
            [...set.intersection(other)].join() === "1,2"
            """,
        ])
    }

    @Test("grouping keeps the order of the first members and calls the function with an index")
    func grouping() throws {
        try check([
            """
            const byName = Object.groupBy("cabca", (c, i) => i === 4 ? 1 : c), odd = Map.groupBy([1, 2, 3], x => x & 1);
            Object.keys(byName).join() === "1,c,a,b" && byName.c.length === 2
                && Object.getPrototypeOf(byName) === null && odd.get(1).join() === "1,3" && odd.size === 2
            """,
            """
            const sym = Symbol("g"), src = [1, 2, 3, 4];
            const grouped = Object.groupBy(src, x => x === 1 ? "__proto__" : x === 2 ? sym : x === 3 ? 0 : "label");
            Object.getPrototypeOf(grouped) === null && grouped["__proto__"].join() === "1"
                && grouped[sym].join() === "2" && grouped["0"].join() === "3" && grouped.label.join() === "4"
            """,
            """
            const list = [1, 2, 3, 4];
            const shrunk = Object.groupBy(list, (x, i) => { if (i === 0) list.length = 2; return x & 1 ? "odd" : "even"; });
            const origIter = Array.prototype[Symbol.iterator];
            Array.prototype[Symbol.iterator] = function* () { yield 10; yield 20; };
            const patched = Object.groupBy([1, 2], x => x > 10 ? "hi" : "lo");
            Array.prototype[Symbol.iterator] = origIter;
            shrunk.odd.join() === "1" && shrunk.even.join() === "2" && patched.lo.join() === "10" && patched.hi.join() === "20"
            """,
        ])
    }

    @Test("a weak collection forgets a key that ends, however many collections have it")
    func weakKeys() throws {
        try check([
            """
            const maps = Array.from({ length: 20 }, () => new WeakMap()), kept = {}, symbol = Symbol();
            for (let i = 0; i < 500; i++) {
                const key = {};
                for (const map of maps) map.set(key, i);
                if (maps[i % 20].get(key) !== i) throw i;
            }
            maps.forEach((map, i) => map.set(kept, { kept, i }).set(symbol, i));
            maps.length = 3;
            const fresh = Array.from({ length: 500 }, () => ({}));
            maps.every((map, i) => map.get(kept).i === i && map.get(symbol) === i && !fresh.some(x => map.has(x)))
                && maps[0].delete(kept) && !maps[0].has(kept) && maps[1].has(kept)
            """,
            """
            const next = new WeakMap(), first = {};
            for (let key = first, i = 0; i < 100000; i++) { const value = {}; next.set(key, value); key = value; }
            const has = next.has(first), second = next.get(next.get(first));
            next.delete(first);
            has && !next.has(first) && next.has(second)
            """,
            """
            const next = new WeakMap(), first = Symbol();
            for (let key = first, i = 0; i < 100000; i++) {
                const value = (i & 1) === 0 ? {} : Symbol();
                next.set(key, value);
                key = value;
            }
            const has = next.has(first), second = next.get(next.get(first));
            next.delete(first);
            has && !next.has(first) && next.has(second)
            """,
            """
            const map = new WeakMap(), kept = {};
            const once = {};
            map.set(once, 1);
            map.delete(once);
            map.set(kept, 42);
            let batch = [];
            for (let i = 0; i < 600; i++) {
                const key = { i };
                batch.push(key);
                map.set(key, i & 1 ? batch[i - 1] : i);
            }
            batch = null;
            map.get(kept) === 42 && !map.has(once)
            """,
            """
            let mapFailed = false;
            try { new Map([,]); } catch (e) { mapFailed = e instanceof TypeError; }
            new Set([,]).size === 1 && new Set([,]).has(undefined) && new Set(new Array(3)).size === 1 && mapFailed
            """,
            """
            const map = new WeakMap(), set = new WeakSet(), keys = [];
            for (let i = 0; i < 64; i++) { const k = { i }; keys.push(k); map.set(k, i); if (i & 1) set.add(k); }
            map.set(keys[0], { replaced: true });
            const untouched = {};
            map.get(untouched) === undefined && !set.has(untouched) && map.get(keys[0]).replaced === true
                && keys.slice(1).every((k, i) => map.get(k) === i + 1 && set.has(k) === Boolean((i + 1) & 1))
            """,
            """
            let ok = true;
            for (let round = 0; round < 3; round++) {
                const wm = new WeakMap(), ws = new WeakSet(), strong = new Map(), keys = [];
                for (let i = 0; i < 300; i++) {
                    const k = { i, round };
                    keys.push(k);
                    wm.set(k, i % 3 === 0 ? 's' + i : i);
                    strong.set(k, i * 2);
                    if (i & 1) ws.add(k);
                }
                for (let i = 0; i < 300; i += 2) ws.delete(keys[i]);
                ws.delete(keys[1]);
                if (ws.has(keys[1]) || !ws.has(keys[3])) ok = false;
                if (wm.get(keys[0]) !== 's0' || wm.get(keys[1]) !== 1 || strong.get(keys[299]) !== 598) ok = false;
                strong.clear();
                if (strong.size !== 0) ok = false;
            }
            ok
            """,
        ])
    }

    @Test("for-in visits enumerable names once and leaves out those that are gone when it reaches them")
    func propertyEnumeration() throws {
        try check([
            """
            const names = object => { const list = []; for (const name in object) list.push(name); return list.join(); };
            const base = { shared: 1, inherited: 2 };
            const object = Object.create(base, { shared: { value: 0 }, own: { value: 1, enumerable: true } });
            const first = names(object) + ";" + names({ b: 1, 2: 1, a: 1 });
            Object.prototype.late = 1;
            const second = names({ x: 1 });
            delete Object.prototype.late;
            first === "own,inherited;2,b,a" && second === "x,late" && names({ x: 1 }) === "x"
            """,
            """
            const object = { a: 1, b: 2, c: 3 }, seen = [];
            for (const name in object) { seen.push(name); delete object.b; object.d = 4; }
            seen.join() === "a,c"
            """,
        ])
    }

    @Test("typed array functions convert, clamp and stop at the end of a buffer that has shrunk")
    func typedArrays() throws {
        try check([
            """
            const floats = new Float32Array([1.5, -0, NaN, 0]), bytes = new Uint8ClampedArray([300, -5, 1.5, 2.5]);
            floats.includes(NaN) && floats.indexOf(NaN) === -1 && Object.is(floats.sort()[0], -0)
                && bytes.join() === "255,0,2,2" && new Int8Array([200]).at(-1) === -56
            """,
            """
            const buffer = new ArrayBuffer(8, { maxByteLength: 8 }), view = new Uint8Array(buffer).fill(7), seen = [];
            try { for (const value of view) { seen.push(value); if (seen.length === 3) buffer.resize(3); } } catch {}
            seen.length === 3 && view.length === 3 && view.indexOf(7, 3) === -1 && view[5] === undefined
            """,
            """
            const view = new DataView(new ArrayBuffer(8));
            view.setInt16(0, 0x1234, true); view.setFloat32(4, 0.5);
            let failed = 0;
            try { view.getUint32(6); } catch (e) { failed = e instanceof RangeError; }
            view.getUint8(0) === 0x34 && view.getFloat32(4) === 0.5 && failed
            """,
            """
            const ab = new ArrayBuffer(8, { maxByteLength: 16 }), ta = new Uint8Array(ab);
            ta.copyWithin(6, 4, { valueOf() { ab.resize(2); return 8; } }).byteLength === 2
            """,
        ])
    }

    @Test("reusable callbacks, spread calls, and native register views preserve arity, throws, and mutation")
    func nativeViewsAndCallbacks() throws {
        try check([
            // Fewer formal params than 3/4, rest params, throws mid-iteration, and bound/proxy fallback.
            """
            const a = [1, 2, 3, 4];
            const mapped = a.map(x => x * 2);
            const reduced = a.reduce((s, x) => s + x, 0);
            const restMap = a.map((...args) => args[0] + args[1] + args[2].length);
            const bound = ((k, x) => x + k).bind(null, 10);
            const boundMap = a.map(bound);
            let thrown = false;
            try { a.forEach(x => { if (x === 3) throw "boom"; }); } catch (e) { thrown = e === "boom"; }
            mapped.join() === "2,4,6,8" && reduced === 10 && restMap.join() === "5,7,9,11"
                && boundMap.join() === "11,12,13,14" && thrown
            """,
            // Source array mutated mid-iteration by callback.
            """
            const a = [1, 2, 3, 4], seen = [];
            a.forEach((v, i) => { seen.push(v); if (i === 0) a.length = 2; });
            seen.join() === "1,2"
            """,
            // flatMap with nested arrays, holes, and proxy array element.
            """
            const nested = [1, 2].flatMap(x => [x, [x * 10]]);
            const sparse = [1, , 3].flatMap(x => [x, x]);
            const proxied = [1].flatMap(() => new Proxy([7, 8], {}));
            nested.length === 4 && nested[1][0] === 10 && sparse.join() === "1,1,3,3"
                && proxied.join() === "7,8"
            """,
            // Spread call into native builtin and JS function, including mutation during call.
            """
            const nums = [3, 9, 1, 7];
            function sumAll() { let s = 0; for (let i = 0; i < arguments.length; i++) s += arguments[i]; return s; }
            const empty = [];
            function mutate(x) { nums.push(99); return x; }
            Math.max(...nums) === 9 && sumAll(...nums) === 20 && sumAll(...empty) === 0
                && mutate(...nums) === 3 && nums.length === 5
            """,
            // Proxy traps via packed lookup, inherited/getter traps, and fixed-property invariants.
            """
            const inheritedHandler = Object.create({ get(t, k) { return k === 'x' ? 42 : t[k]; } });
            const p1 = new Proxy({ a: 1 }, inheritedHandler);
            const getterHandler = { get has() { return () => false; } };
            const ro = {};
            Object.defineProperty(ro, 'k', { value: 1, writable: false, configurable: false });
            let getErr = false, setErr = false, hasErr = false, hasNonExtErr = false;
            const nonExt = Object.preventExtensions({ c: 1 });
            try { new Proxy(ro, { get: () => 2 }).k; } catch (e) { getErr = e instanceof TypeError; }
            try { new Proxy(ro, { set: () => true }).k = 2; } catch (e) { setErr = e instanceof TypeError; }
            try { 'k' in new Proxy(ro, getterHandler); } catch (e) { hasErr = e instanceof TypeError; }
            try { 'c' in new Proxy(nonExt, { has: () => false }); } catch (e) { hasNonExtErr = e instanceof TypeError; }
            p1.x === 42 && p1.a === 1 && getErr && setErr && hasErr && hasNonExtErr
            """,
            // Reflect.get own data fast path vs getter, inherited, symbol, and toString key.
            """
            const sym = Symbol('s');
            const proto = { p: 5 };
            const target = Object.create(proto);
            target.d = 7;
            target[sym] = 11;
            Object.defineProperty(target, 'g', { get() { return this.d * 2; } });
            const keyObj = { toString: () => 'd' };
            Reflect.get(target, 'd') === 7 && Reflect.get(target, 'p') === 5
                && Reflect.get(target, 'g', { d: 3 }) === 6 && Reflect.get(target, sym) === 11
                && Reflect.get(target, keyObj) === 7
            """,
            // Reflect.set, Reflect.has, Reflect.ownKeys direct bodies and fallbacks.
            """
            const sym = Symbol('r');
            const obj = { a: 1, [sym]: 2 };
            Object.defineProperty(obj, 'ro', { value: 5, writable: false, configurable: false });
            const arr = [10, 20];
            let err = false;
            try { Reflect.set(1, 'a', 2); } catch (e) { err = e instanceof TypeError; }
            let hasErr = false;
            try { Reflect.has(1, 'a'); } catch (e) { hasErr = e instanceof TypeError; }
            const ok = Reflect.set(obj, 'a', 9) === true && obj.a === 9
                && Reflect.set(obj, 'ro', 6) === false && obj.ro === 5
                && Reflect.set(obj, 'a', 4, { a: 0 }) === true && obj.a === 9
                && Reflect.has(obj, 'a') === true && Reflect.has(obj, 'toString') === true
                && Reflect.has(arr, '0') === true && Reflect.has(arr, 'length') === true
                && Reflect.ownKeys(obj).length === 3
                && Reflect.ownKeys({ x: 1, y: 2 }).join(',') === 'x,y'
                && err && hasErr;
            ok
            """,
            // Proxy handler trap-slot caching invalidates on overwrite, delete, accessor conversion, and revoke.
            """
            const target = { a: 1 };
            const handler = {
                get(t, k) { return t[k] + 1; },
                set(t, k, v) { t[k] = v; return true; },
                has(t, k) { return k in t; },
            };
            const { proxy, revoke } = Proxy.revocable(target, handler);
            const first = proxy.a === 2 && ('a' in proxy) && ((proxy.a = 5) === 5) && target.a === 5;
            handler.get = (t, k) => t[k] + 10;
            const second = proxy.a === 15;
            delete handler.get;
            const third = proxy.a === 5;
            Object.defineProperty(handler, 'get', { get() { return (t, k) => t[k] + 100; }, configurable: true });
            const fourth = proxy.a === 105;
            Object.defineProperty(handler, 'get', { value: 123, configurable: true });
            let notFnErr = false;
            try { proxy.a; } catch (e) { notFnErr = e instanceof TypeError; }
            revoke();
            let revokedGet = false, revokedSet = false, revokedHas = false;
            try { proxy.a; } catch (e) { revokedGet = e instanceof TypeError; }
            try { proxy.a = 1; } catch (e) { revokedSet = e instanceof TypeError; }
            try { 'a' in proxy; } catch (e) { revokedHas = e instanceof TypeError; }
            first && second && third && fourth && notFnErr && revokedGet && revokedSet && revokedHas
            """,
            // Nested yield* delegation preserves throws, returns, external inner steps, and outer close.
            """
            const log = [];
            function* innerThrow() { yield 1; throw "boom"; }
            function* middleThrow() {
                try { yield* innerThrow(); } catch (e) { log.push("caught:" + e); yield 2; } finally { log.push("fin"); }
                return 9;
            }
            function* outerThrow() { const r = yield* middleThrow(); log.push("ret:" + r); yield 3; }
            const g1 = outerThrow();
            const vals1 = [g1.next().value, g1.next().value, g1.next().value, g1.next().done];

            function* leaf(n) { yield n; return n * 10; }
            function* wrap(it) { return yield* it; }
            const sub = leaf(4);
            const g2 = wrap(wrap(sub));
            const a = g2.next().value;
            const b = sub.return(7);
            const c = g2.next();

            const sub2 = (function* () { try { yield 10; yield 20; } finally { log.push("closed"); } })();
            const g3 = wrap(wrap(sub2));
            const d = g3.next().value;
            const e = g3.return(99);

            vals1.join() === "1,2,3,true"
                && log.join() === "caught:boom,fin,ret:9,closed"
                && a === 4 && b.done && b.value === 7 && c.done && c.value === undefined
                && d === 10 && e.done && e.value === 99
            """,
            // Custom iterator result recycling leaves escaped and reused result objects intact.
            """
            const saved = [];
            const escaped = {
                [Symbol.iterator]() {
                    let i = 0;
                    return {
                        next() {
                            const r = { value: i++, done: i > 3 };
                            saved.push(r);
                            return r;
                        },
                    };
                },
            };
            const out1 = [];
            for (const x of escaped) out1.push(x);
            const shared = { value: 0, done: false };
            const reused = {
                [Symbol.iterator]() {
                    let i = 0;
                    return {
                        next() {
                            if (i < 3) { shared.value = ++i; shared.done = false; }
                            else { shared.value = undefined; shared.done = true; }
                            return shared;
                        },
                    };
                },
            };
            const out2 = [];
            for (const x of reused) out2.push(x);
            let selfRef;
            const getterEscape = {
                [Symbol.iterator]() {
                    let done = false;
                    return {
                        next() {
                            if (done) return { value: undefined, done: true };
                            done = true;
                            return { get value() { selfRef = this; return 42; }, done: false };
                        },
                    };
                },
            };
            const out3 = [...getterEscape];
            out1.join() === "0,1,2"
                && saved.length === 4 && saved[0].value === 0 && saved[2].value === 2 && saved[3].done === true
                && out2.join() === "1,2,3"
                && out3.join() === "42" && selfRef.value === 42
            """,
            // Entry tuple reuse preserves identity when tuples escape or become WeakMap keys.
            """
            const items = [10, 20, 30];
            let sum = 0;
            for (const [i, x] of items.entries()) sum += i * 100 + x;
            const saved = [];
            for (const pair of items.entries()) saved.push(pair);
            const wm = new WeakMap();
            const seen = [];
            for (const pair of items.entries()) { wm.set(pair, pair[0] + 1); seen.push(wm.get(pair)); }
            const map = new Map([[1, "a"], [2, "b"], [3, "c"]]);
            const mapSaved = [];
            for (const entry of map) mapSaved.push(entry);
            let mapSum = "";
            for (const [k, v] of map) mapSum += k + v;
            sum === 360
                && saved.length === 3 && saved[0] !== saved[1] && saved[1] !== saved[2]
                && saved[0].join() === "0,10" && saved[2].join() === "2,30"
                && seen.join() === "1,2,3"
                && mapSaved.length === 3 && mapSaved[0] !== mapSaved[1]
                && mapSaved[0].join() === "1,a" && mapSaved[2].join() === "3,c"
                && mapSum === "1a2b3c"
            """,
            // Fused Iterator Helper pipelines match spec for counters, short-circuit take, errors,
            // re-entrancy, and monkey-patched next/return.
            """
            const calls = [];
            const r1 = [1, 2, 3, 4, 5, 6].values()
                .map((x, i) => { calls.push("m" + i); return x * 2; })
                .filter((x, i) => { calls.push("f" + i); return x > 4; })
                .drop(1)
                .take(2)
                .reduce((acc, x, i) => { calls.push("r" + i); return acc + x; }, 0);
            const r2 = [1, 2, 3, 4].values().map(x => x * 10).reduce((a, b) => a + b);
            const r3 = [1, 2, 3].values().map(() => { throw "never"; }).take(0).reduce((a, b) => a + b, 7);
            let emptyErr = false;
            try { [1, 2].values().take(0).reduce((a, b) => a + b); } catch (e) { emptyErr = e instanceof TypeError; }
            let reentrantErr = false;
            const selfPipe = [1, 2, 3].values().map(x => { selfPipe.next(); return x; });
            try { selfPipe.reduce((a, b) => a + b, 0); } catch (e) { reentrantErr = e instanceof TypeError; }
            let closed = 0;
            const arrIter = [1, 2, 3, 4].values();
            arrIter.return = () => { closed++; return { done: true }; };
            const r4 = arrIter.take(2).reduce((a, b) => a + b, 0);
            const customNext = [1, 2].values();
            let customCalls = 0;
            const origNext = customNext.next.bind(customNext);
            customNext.next = () => { customCalls++; return origNext(); };
            const r5 = customNext.map(x => x + 1).reduce((a, b) => a + b, 0);
            let midErr = false;
            const boomPipe = [1, 2, 3].values().map(x => { if (x === 2) throw "boom"; return x; });
            try { boomPipe.filter(Boolean).reduce((a, b) => a + b, 0); } catch (e) { midErr = e === "boom"; }
            // Non-outermost take(1) must not read or step past its limit even if downstream drops or maps.
            let getterHit = false;
            const arrMap = [1, 2];
            const r6 = arrMap.values()
                .take(1)
                .map(x => {
                    Object.defineProperty(arrMap, 1, { get() { getterHit = true; return 99; } });
                    return x * 3;
                })
                .reduce((a, b) => a + b, 0);
            const arrFilter = [1, 2];
            const r7 = arrFilter.values()
                .take(1)
                .filter(() => {
                    Object.defineProperty(arrFilter, 1, { get() { getterHit = true; return 99; } });
                    return false;
                })
                .reduce((a, b) => a + b, 5);
            r1 === 18 && calls.join() === "m0,f0,m1,f1,m2,f2,m3,f3,r0,m4,f4,r1"
                && r2 === 100 && r3 === 7 && emptyErr && reentrantErr
                && r4 === 3 && closed === 1 && r5 === 5 && customCalls === 3
                && midErr && boomPipe.next().done === true
                && r6 === 3 && r7 === 5 && !getterHit
            """,
            // Keyed collection number canonicalization, inline string keys, object->plain overwrite,
            // and small-set algebra boundaries.
            """
            const m = new Map();
            m.set(-0, "zero");
            m.set(NaN, "nan1");
            m.set(NaN, "nan2");
            m.set("k1", "s1");
            m.set("longer-string-key-value", "s2");
            const obj = { id: 1 };
            m.set(obj, { nested: true });
            m.set(obj, 42);
            const s1 = new Set([1, 2, 3, 4, 5, 6]);
            const s2 = new Set([4, 5, 6, 7]);
            const s3 = new Set([2, 3]);
            m.get(0) === "zero" && m.get(NaN) === "nan2" && m.get("k1") === "s1"
                && m.get("longer-string-key-value") === "s2" && m.get(obj) === 42
                && s1.union(s2).size === 7 && s1.intersection(s2).size === 3
                && s1.difference(s2).size === 3 && s3.isSubsetOf(s1) && !s2.isSubsetOf(s1)
                && !s1.isDisjointFrom(s2) && s3.isDisjointFrom(new Set([9, 10]))
            """,
        ])
    }

    @Test(
        "matchAll reuse, /v Unicode sets, groupBy sessions, weak transitions, and custom iterator fast paths preserve spec semantics"
    )
    func outliersFastPaths() throws {
        try check([
            // /v Unicode property sets with Latin-1 matches, non-escaping matchAll reuse, escaping retention,
            // non-global TypeError, and custom Symbol.matchAll override.
            """
            const rx = /[\\p{L}--[a-m]]+/gv;
            const text = "alpha \\u00e9t\\u00e9 omega \\u00f1u";
            const summary = [];
            for (const m of text.matchAll(rx)) summary.push(m[0] + "@" + m.index);
            const kept = [];
            for (const m of text.matchAll(rx)) kept.push(m);
            const distinct = kept.length === summary.length && kept[0] !== kept[1]
                && kept.every((m, i) => m[0] + "@" + m.index === summary[i] && m.input === text);
            const rx2 = new RegExp("[\\\\p{L}--[a-m]]+", "gv");
            const compiled = [];
            for (const m of text.matchAll(rx2)) compiled.push(m[0]);
            let nonGlobalErr = false;
            try { "abc".matchAll(/a/v); } catch (e) { nonGlobalErr = e instanceof TypeError; }
            const custom = /a/g;
            custom[Symbol.matchAll] = () => ["override"];
            const overridden = [...("abc".matchAll(custom))].join();
            let sameVarOk = true;
            for (const m of "x1 y2".matchAll(/[a-z]+/gv)) {
                if (m.input !== "x1 y2") sameVarOk = false;
            }
            for (const m of "p3 q4".matchAll(/[a-z]+/gv)) {
                if (m.input !== "p3 q4") sameVarOk = false;
            }
            distinct && compiled.join() === kept.map(m => m[0]).join()
                && nonGlobalErr && overridden === "override" && sameVarOk
            """,
            // Object.groupBy and Map.groupBy with alternating ASCII keys, >2 keys, digit keys, symbols,
            // and callback throws.
            """
            const sym = Symbol("g");
            const g1 = Object.groupBy([1, 2, 3, 4, 5], x => x & 1 ? "odd" : "even");
            const g2 = Object.groupBy([0, 1, 2, 3], x => x === 3 ? sym : x % 3);
            const g3 = Map.groupBy([1, 2, 3, 4], x => x & 1 ? "a" : 2);
            const g4 = Object.groupBy([1, 2, 3], x => x === 1 ? "k1" : x === 2 ? "k2" : "k3");
            let objErr = false, mapErr = false;
            try { Object.groupBy([1, 2], x => { if (x === 2) throw "stop"; return "a"; }); } catch (e) { objErr = e === "stop"; }
            try { Map.groupBy([1, 2], x => { if (x === 2) throw "stop"; return "a"; }); } catch (e) { mapErr = e === "stop"; }
            g1.odd.join() === "1,3,5" && g1.even.join() === "2,4"
                && g2["0"].join() === "0" && g2["1"].join() === "1" && g2["2"].join() === "2" && g2[sym].join() === "3"
                && g3.get("a").join() === "1,3" && g3.get(2).join() === "2,4"
                && g4.k1.join() === "1" && g4.k2.join() === "2" && g4.k3.join() === "3"
                && objErr && mapErr
            """,
            // WeakMap transitioning from plain-only values to heap references and objects, overwriting existing
            // keys, and bulk death/reuse across rounds.
            """
            let ok = true;
            for (let round = 0; round < 3; round++) {
                const wm = new WeakMap(), ws = new WeakSet(), keys = [];
                for (let i = 0; i < 40; i++) {
                    const k = { i, round };
                    keys.push(k);
                    wm.set(k, i);
                    if (i & 1) ws.add(k);
                }
                wm.set(keys[0], 999);
                if (wm.get(keys[0]) !== 999) ok = false;
                const payload = { nested: round };
                wm.set(keys[1], payload);
                wm.set(keys[2], "plain-overwrite");
                if (wm.get(keys[1]) !== payload || wm.get(keys[2]) !== "plain-overwrite") ok = false;
                if (wm.get(keys[3]) !== 3 || !ws.has(keys[3]) || ws.has(keys[4])) ok = false;
                wm.set(keys[1], 7);
                if (wm.get(keys[1]) !== 7) ok = false;
            }
            ok
            """,
            // Custom JS iterator fast path: normal completion, getter done/value, non-object result, throw, break/return.
            """
            let closed = 0;
            const make = n => ({
                [Symbol.iterator]() {
                    let i = 0;
                    return {
                        next: () => i < n ? { value: i++, done: false } : { value: undefined, done: true },
                        return() { closed++; return {}; },
                    };
                },
            });
            let sum = 0;
            for (const x of make(10)) sum += x;
            for (const x of make(10)) { if (x === 3) break; sum += x; }
            const getterIt = {
                [Symbol.iterator]() {
                    let i = 0;
                    return {
                        next() {
                            return {
                                get done() { return i >= 2; },
                                get value() { return i++ * 10; },
                            };
                        },
                    };
                },
            };
            const getterVals = [];
            for (const x of getterIt) getterVals.push(x);
            let badRes = false, threw = false;
            try { for (const x of { [Symbol.iterator]: () => ({ next: () => 42 }) }) {} } catch (e) { badRes = e instanceof TypeError; }
            try { for (const x of { [Symbol.iterator]: () => ({ next: () => { throw "iter-err"; } }) }) {} } catch (e) { threw = e === "iter-err"; }
            sum === 48 && closed === 1 && getterVals.join() === "0,10" && badRes && threw
            """,
        ])
    }
}
