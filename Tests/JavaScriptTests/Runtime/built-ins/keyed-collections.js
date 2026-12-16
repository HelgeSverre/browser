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
});
