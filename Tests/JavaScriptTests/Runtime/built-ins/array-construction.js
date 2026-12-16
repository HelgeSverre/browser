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

describe("TypedArray.from", () => {
    test("inherits from the abstract constructor and maps string elements with thisArg", () => {
        class Bytes extends Uint8Array {}
        const bytes = Bytes.from("AZ", function (letter, index) {
            return letter.charCodeAt(0) + this.offset + index;
        }, {offset: 1});
        expect(bytes instanceof Bytes).toBe(true);
        expect([bytes.length, bytes[0], bytes[1]]).toEqual([2, 66, 92]);
        expect(Object.getPrototypeOf(Uint8Array).from).toBe(Uint8Array.from);
        expect(Uint8Array.from.length).toBe(1);
    });

    test("collects iterators before construction but reads array-like elements during mapping", () => {
        const events = [];
        function Allocate(length) {
            events.push("allocate", length);
            return new Uint8Array(length + 1);
        }
        const source = {
            length: 2,
            get 0() { events.push("read"); return -1; },
            get 1() { events.push("read"); return 258; }
        };
        function map(value) {
            events.push("map");
            return value;
        }
        const bytes = Uint8Array.from.call(Allocate, source, map);
        expect(events).toEqual(["allocate", 2, "read", "map", "read", "map"]);
        expect([bytes.length, bytes[0], bytes[1]]).toEqual([3, 255, 2]);
        events.length = 0;
        source[Symbol.iterator] = Array.prototype.values;
        Uint8Array.from.call(Allocate, source, map);
        expect(events).toEqual(["read", "read", "allocate", 2, "map", "map"]);
    });

    test("reads typed array inputs through their iterator before mapping", () => {
        const source = new Uint8Array([2, 3]);
        const copy = Uint8Array.from(source, value => {
            source[1] = 6;
            return value;
        });
        expect(copy[1]).toBe(3);
        source[Symbol.iterator] = null;
        expect(Uint8Array.from(source)[1]).toBe(6);
    });

    test("validates receiver and mapper before iteration, then checks the constructed view", () => {
        const source = { get [Symbol.iterator]() { throw new RangeError(); } };
        expect(() => Uint8Array.from.call(() => {}, source)).toThrow(TypeError);
        expect(() => Uint8Array.from(source, null)).toThrow(TypeError);
        expect(() => Uint8Array.from(source)).toThrow(RangeError);
        expect(() => Uint8Array.from.call(Array, [])).toThrow(TypeError);
        function Short() { return new Uint8Array(0); }
        expect(() => Uint8Array.from.call(Short, [1])).toThrow(TypeError);
        expect(() => Uint8Array.from({ length: Infinity })).toThrow(RangeError);
    });
});
