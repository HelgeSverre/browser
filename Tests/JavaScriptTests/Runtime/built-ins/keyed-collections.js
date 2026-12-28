describe("keyed collections", () => {
    test("Map and Set preserve insertion order and compare keys with SameValueZero", () => {
        const groups = Map.groupBy(["é", "e\u0301", -0, +0, NaN, NaN], value => value);
        const map = new Map([["a", 1], [NaN, 2]]);
        map.set(-0, 3).set("a", 4);
        map.delete(NaN);
        const set = new Set([1, 1, "1", 2]);
        expect([groups.size, groups.get("e\u0301").length, groups.get(0).length, groups.get(NaN).length,
            map.size, map.get(0), [...map].map(([key, value]) => `${key}=${value}`).join(";"),
            [...set], set.has("1")])
            .toEqual([4, 1, 2, 2, 2, 3, "a=4;0=3", [1, "1", 2], true]);
    });

    test("collection iterators observe additions and weak collections require objects", () => {
        const set = new Set([1, 2]);
        const seen = [];
        for (const value of set) {
            seen.push(value);
            if (value === 1) set.add(3);
        }
        const key = {};
        const weakMap = new WeakMap([[key, 1]]);
        const weakSet = new WeakSet([key]);
        expect([seen, weakMap.get(key), weakMap.has({}), weakSet.has(key)]).toEqual([[1, 2, 3], 1, false, true]);
        expect(() => new WeakMap().set(1, 1)).toThrow(TypeError);
        expect(() => Map()).toThrow(TypeError);
    });

    test("Set methods combine and compare sets, maps, and set-like records", () => {
        const a = new Set([1, 2, 3, NaN]);
        const b = new Set([3, 4, NaN]);
        const map = new Map([[2, "x"], [4, "y"]]);
        const setLike = {
            size: 2,
            has(value) { return value === 2 || value === 5; },
            keys() { return [2, 5].values(); },
        };

        expect([...a.union(b)]).toEqual([1, 2, 3, NaN, 4]);
        expect([...a.intersection(b)]).toEqual([3, NaN]);
        expect([...a.difference(b)]).toEqual([1, 2]);
        expect([...a.symmetricDifference(b)]).toEqual([1, 2, 4]);
        expect([...a.intersection(map)]).toEqual([2]);
        expect([...a.union(setLike)]).toEqual([1, 2, 3, NaN, 5]);
        expect(new Set([2, 3]).isSubsetOf(a)).toBe(true);
        expect(new Set([2, 9]).isSubsetOf(a)).toBe(false);
        expect(a.isSupersetOf(new Set([1, NaN]))).toBe(true);
        expect(a.isSupersetOf(b)).toBe(false);
        expect(new Set([1, 2]).isDisjointFrom(new Set([3, 4]))).toBe(true);
        expect(new Set([1, 2]).isDisjointFrom(new Set([2, 3]))).toBe(false);

        class SubSet extends Set {
            static get [Symbol.species]() { throw new Error("species must not be accessed"); }
        }
        const subResult = new SubSet([1]).union(new Set([2]));
        expect(Object.getPrototypeOf(subResult)).toBe(Set.prototype);

        for (const name of [
            "union", "intersection", "difference", "symmetricDifference",
            "isSubsetOf", "isSupersetOf", "isDisjointFrom",
        ]) {
            const desc = Object.getOwnPropertyDescriptor(Set.prototype, name);
            expect([desc.writable, desc.enumerable, desc.configurable, desc.value.name, desc.value.length])
                .toEqual([true, false, true, name, 1]);
            expect(() => new Set.prototype[name]()).toThrow(TypeError);
        }
    });

    test("Set methods validate Set records, canonicalize -0, and respect size branches", () => {
        const set = new Set([1, 2]);
        expect(() => Set.prototype.union.call({}, null)).toThrow(TypeError);
        expect(() => set.union(null)).toThrow(TypeError);
        expect(() => set.union({ size: undefined, has() {}, keys() {} })).toThrow(TypeError);
        expect(() => set.union({ size: NaN, has() {}, keys() {} })).toThrow(TypeError);
        expect(() => set.union({ size: -1, has() {}, keys() {} })).toThrow(RangeError);
        expect(() => set.union({ size: -Infinity, has() {}, keys() {} })).toThrow(RangeError);
        expect(() => set.union({ size: 1, has: 1, keys() {} })).toThrow(TypeError);
        expect(() => set.union({ size: 1, has() {}, keys: 1 })).toThrow(TypeError);

        // -0.5 truncates toward zero to 0 (valid) and Infinity chooses the has() branch.
        const zeroTrunc = { size: -0.5, has() { throw new Error("unexpected has"); }, keys() { return [].values(); } };
        expect([...set.intersection(zeroTrunc)]).toEqual([]);

        const seenHas = [];
        const infinite = {
            size: Infinity,
            has(value) { seenHas.push(value); return value === 2; },
            keys() { throw new Error("unexpected keys"); },
        };
        expect([...set.intersection(infinite)]).toEqual([2]);
        expect(seenHas).toEqual([1, 2]);
        expect(set.isSupersetOf(infinite)).toBe(false);

        const minusZeroLike = { size: 1, has() { return true; }, keys() { return [-0].values(); } };
        expect(Object.is([...new Set([-0])][0], +0)).toBe(true);
        expect(Object.is([...new Set().union(minusZeroLike)][0], +0)).toBe(true);
        expect(Object.is([...new Set([0, 1]).intersection(minusZeroLike)][0], +0)).toBe(true);
        expect(Object.is([...new Set().symmetricDifference(minusZeroLike)][0], +0)).toBe(true);
        expect([...new Set([0, 1]).difference(minusZeroLike)]).toEqual([1]);
    });

    test("Set methods close iterators on early exit and handle live mutations", () => {
        for (const method of ["isSupersetOf", "isDisjointFrom"]) {
            let closed = 0;
            const set = method === "isSupersetOf" ? new Set([1, 2]) : new Set([1, 2, 3]);
            const other = {
                size: 2,
                has() { throw new Error("unexpected has"); },
                keys() {
                    let i = 0;
                    const items = method === "isSupersetOf" ? [1, 9, 2] : [9, 2, 3];
                    return {
                        next() { return i < items.length ? { done: false, value: items[i++] } : { done: true }; },
                        return() { closed += 1; return { done: true }; },
                    };
                },
            };
            expect(set[method](other)).toBe(false);
            expect(closed).toBe(1);

            const badReturn = {
                size: 2,
                has() {},
                keys() {
                    return {
                        next() { return { done: false, value: method === "isSupersetOf" ? 9 : 1 }; },
                        return() { return 42; },
                    };
                },
            };
            expect(() => set[method](badReturn)).toThrow(TypeError);
        }

        // difference with this.size <= other.size iterates its initial copy, ignoring mutations to this.
        const diffBase = new Set(["a", "b"]);
        const diffResult = diffBase.difference({
            size: 2,
            has(v) {
                if (v === "a") {
                    diffBase.delete("b");
                    diffBase.add("c");
                }
                return v === "a";
            },
            keys() { throw new Error("unexpected keys"); },
        });
        expect([...diffResult]).toEqual(["b"]);

        // intersection with this.size <= other.size iterates live this and deduplicates re-added entries.
        const interBase = new Set(["a", "b"]);
        const interResult = interBase.intersection({
            size: 2,
            has(v) {
                if (v === "a" && !interBase.has("c")) {
                    interBase.delete("a");
                    interBase.add("a");
                    interBase.add("c");
                }
                return v === "a" || v === "c";
            },
            keys() { throw new Error("unexpected keys"); },
        });
        expect([...interResult]).toEqual(["a", "c"]);

        // symmetricDifference handles duplicate keys from other and live mutations to this.
        const symBase = new Set(["a", "b"]);
        const symResult = symBase.symmetricDifference({
            size: 4,
            has() { throw new Error("unexpected has"); },
            keys() {
                const values = ["x", "x", "a", "a", "b"];
                let i = 0;
                return {
                    next() {
                        if (i === 4) symBase.delete("b");
                        return i < values.length ? { done: false, value: values[i++] } : { done: true };
                    },
                };
            },
        });
        expect([...symResult]).toEqual(["b", "x"]);
    });

    test("Map getOrInsert and getOrInsertComputed follow Upsert semantics", () => {
        for (const name of ["getOrInsert", "getOrInsertComputed"]) {
            const desc = Object.getOwnPropertyDescriptor(Map.prototype, name);
            expect([desc.writable, desc.enumerable, desc.configurable, desc.value.name, desc.value.length])
                .toEqual([true, false, true, name, 2]);
            expect(() => new Map.prototype[name]()).toThrow(TypeError);
            expect(() => Map.prototype[name].call({}, "k", () => 1)).toThrow(TypeError);
            expect(() => Map.prototype[name].call(new Set(), "k", () => 1)).toThrow(TypeError);
            expect(() => Map.prototype[name].call(new WeakMap(), "k", () => 1)).toThrow(TypeError);
        }

        const map = new Map([["present", undefined], [NaN, "nan-val"]]);
        expect(map.getOrInsert("present", "fallback")).toBe(undefined);
        expect(map.getOrInsert(NaN, "other")).toBe("nan-val");
        expect(map.getOrInsert(-0, "zero")).toBe("zero");
        expect(Object.is([...map.keys()][2], +0)).toBe(true);
        expect(map.getOrInsert(+0, "second")).toBe("zero");

        let called = 0;
        expect(map.getOrInsertComputed("present", () => { called += 1; return 1; })).toBe(undefined);
        expect(called).toBe(0);
        expect(() => map.getOrInsertComputed("present", 42)).toThrow(TypeError);

        const zeroMap = new Map();
        let receivedKey = null;
        let receivedThis = "unset";
        let argCount = -1;
        const computed = zeroMap.getOrInsertComputed(-0, function (k) {
            "use strict";
            receivedKey = k;
            receivedThis = this;
            argCount = arguments.length;
            return "computed-zero";
        });
        expect(computed).toBe("computed-zero");
        expect(Object.is(receivedKey, +0)).toBe(true);
        expect(receivedThis).toBe(undefined);
        expect(argCount).toBe(1);
        expect(Object.is([...zeroMap.keys()][0], +0)).toBe(true);

        const mutated = new Map([["a", 1]]);
        const result = mutated.getOrInsertComputed("b", key => {
            mutated.set(key, "intermediate");
            mutated.set("c", 3);
            return "final";
        });
        expect(result).toBe("final");
        expect([...mutated.entries()]).toEqual([["a", 1], ["b", "final"], ["c", 3]]);

        expect(() => mutated.getOrInsertComputed("d", () => { throw new RangeError("boom"); }))
            .toThrow(RangeError);
        expect(mutated.has("d")).toBe(false);
    });

    test("WeakMap getOrInsert and getOrInsertComputed validate weak keys and callbacks", () => {
        for (const name of ["getOrInsert", "getOrInsertComputed"]) {
            const desc = Object.getOwnPropertyDescriptor(WeakMap.prototype, name);
            expect([desc.writable, desc.enumerable, desc.configurable, desc.value.name, desc.value.length])
                .toEqual([true, false, true, name, 2]);
            expect(() => new WeakMap.prototype[name]()).toThrow(TypeError);
            expect(() => WeakMap.prototype[name].call({}, {}, () => 1)).toThrow(TypeError);
            expect(() => WeakMap.prototype[name].call(new Map(), {}, () => 1)).toThrow(TypeError);
        }

        const weak = new WeakMap();
        const objKey = {};
        const symKey = Symbol("local");
        const regSym = Symbol.for("global-weakmap-upsert");

        for (const invalid of [null, undefined, 1, "str", true, regSym]) {
            expect(() => weak.getOrInsert(invalid, 1)).toThrow(TypeError);
            expect(() => weak.getOrInsertComputed(invalid, () => 1)).toThrow(TypeError);
        }

        expect(weak.getOrInsert(objKey, undefined)).toBe(undefined);
        expect(weak.has(objKey)).toBe(true);
        expect(weak.getOrInsert(objKey, "ignored")).toBe(undefined);
        expect(weak.getOrInsert(symKey, "sym-val")).toBe("sym-val");
        expect(weak.get(symKey)).toBe("sym-val");

        let called = 0;
        expect(weak.getOrInsertComputed(objKey, () => { called += 1; return "nope"; })).toBe(undefined);
        expect(called).toBe(0);
        expect(() => weak.getOrInsertComputed(objKey, null)).toThrow(TypeError);

        const fresh = {};
        const overwritten = weak.getOrInsertComputed(fresh, function (k) {
            "use strict";
            expect(this).toBe(undefined);
            expect(k).toBe(fresh);
            expect(arguments.length).toBe(1);
            weak.set(k, "from-callback");
            return "winner";
        });
        expect(overwritten).toBe("winner");
        expect(weak.get(fresh)).toBe("winner");

        const failKey = {};
        expect(() => weak.getOrInsertComputed(failKey, () => { throw new RangeError("fail"); }))
            .toThrow(RangeError);
        expect(weak.has(failKey)).toBe(false);
    });

    test("pooled collections preserve live iterators and batch-freed weak keys preserve live aliases", () => {
        function makeIter() {
            const set = new Set([10, 20, 30]);
            return set.values();
        }
        const liveIter = makeIter();
        expect(liveIter.next().value).toBe(10);
        // Allocate and discard many small Sets to trigger collection and wrapper pooling.
        let sum = 0;
        for (let i = 0; i < 64; i++) {
            const a = new Set([1, 2, 3, i]);
            const b = new Set([2, 3, 4]);
            sum += a.union(b).size + a.intersection(b).size + a.difference(b).size;
        }
        expect(sum).toBe(569);
        expect(liveIter.next().value).toBe(20);
        expect(liveIter.next().value).toBe(30);
        expect(liveIter.next().done).toBe(true);

        const weak = new WeakMap();
        const marks = new WeakSet();
        const map = new Map();
        const survivor = { id: -1 };
        weak.set(survivor, 99);
        marks.add(survivor);
        map.set(survivor, 198);
        for (let round = 0; round < 12; round++) {
            const keys = [];
            for (let i = 0; i < 128; i++) {
                const k = { id: i };
                keys.push(k);
                weak.set(k, i);
                map.set(k, i * 2);
                if (i & 1) marks.add(k);
            }
            // Keep survivor in one batch alongside dying keys to test partial compaction.
            keys.push(survivor);
            let total = 0;
            for (const k of keys) total += weak.get(k) + map.get(k) + (marks.has(k) ? 1 : 0);
            expect(total).toBe(24746);
            map.clear();
            map.set(survivor, 198);
        }
        expect(weak.get(survivor)).toBe(99);
        expect(marks.has(survivor)).toBe(true);
        expect(map.get(survivor)).toBe(198);
    });
});
