describe("array construction", () => {
    test("species constructors, flattening, and copy methods preserve their contracts", () => {
        class Stack extends Array {}
        const stack = Stack.from(new Set([3, 1, 2]), value => value * 2);
        const source = [3, 1, 2];
        expect(stack instanceof Stack).toBe(true);
        expect(stack.map(String) instanceof Stack).toBe(true);
        expect(stack.length).toBe(3);
        expect(stack[0]).toBe(6);
        expect(stack[1]).toBe(2);
        expect(stack[2]).toBe(4);
        const singleton = Stack.of(7);
        expect(singleton instanceof Stack).toBe(true);
        expect(singleton.length).toBe(1);
        expect(singleton[0]).toBe(7);
        expect([1, [2, [3, [4]]]].flat(2)).toEqual([1, 2, 3, [4]]);
        expect([1, 2].flatMap(value => [value, value])).toEqual([1, 1, 2, 2]);
        expect([1, 2, 3, 4, 5].copyWithin(1, 0, 3)).toEqual([1, 1, 2, 3, 5]);
        expect(source.toSorted()).toEqual([1, 2, 3]);
        expect(source).toEqual([3, 1, 2]);
        expect(source.with(-1, 9)).toEqual([3, 1, 9]);
        expect([1, 2, 3].findLast(value => value < 3)).toBe(2);
        expect(new Array(3).fill(0).at(-1)).toBe(0);
    });

    test("concat uses Symbol.isConcatSpreadable and grouping creates records", () => {
        const spreadable = { length: 2, 0: "a", 1: "b", [Symbol.isConcatSpreadable]: true };
        const groups = Object.groupBy([1, 2, 3], value => value % 2 ? "odd" : "even");
        expect([["x"].concat(spreadable, [1]), Object.keys(groups), Object.fromEntries([["a", 1]]).a])
            .toEqual([["x", "a", "b", 1], ["odd", "even"], 1]);
    });
});
