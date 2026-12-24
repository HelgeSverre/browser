/** An iterator over `values` that counts calls of `next` and `return`. */
function source(...values) {
    return {
        __proto__: Iterator.prototype,
        steps: 0,
        closed: 0,
        next() { return { value: values[this.steps++], done: this.steps > values.length }; },
        return() { this.closed++; return {}; },
    };
}

describe("Iterator", () => {
    test("the constructor is abstract and its prototype underlies built-in iterators", () => {
        class Count extends Iterator {}
        expect(() => Iterator()).toThrow(TypeError);
        expect(() => new Iterator()).toThrow(TypeError);
        expect(new Count() instanceof Iterator).toBe(true);
        expect([][Symbol.iterator]() instanceof Iterator).toBe(true);
        expect((function* () {})() instanceof Iterator).toBe(true);
        expect(Iterator.prototype.constructor).toBe(Iterator);
        expect(Iterator.prototype[Symbol.toStringTag]).toBe("Iterator");
        const own = { __proto__: Iterator.prototype };
        own[Symbol.toStringTag] = "Own";
        expect(Object.getOwnPropertyDescriptor(own, Symbol.toStringTag).value).toBe("Own");
        expect(() => { "use strict"; Iterator.prototype.constructor = 1; }).toThrow(TypeError);
    });

    test("helpers are lazy and pass values with their index", () => {
        const input = source(3, 4, 5, 6);
        const helper = input.map((value, index) => value * 10 + index).filter(value => value % 2 === 1);
        expect(input.steps).toBe(0);
        expect(helper.next()).toEqual({ value: 41, done: false });
        expect(input.steps).toBe(2);
        expect(helper.toArray()).toEqual([63]);
        expect(helper.next()).toEqual({ value: undefined, done: true });
        expect(Object.prototype.toString.call(helper)).toBe("[object Iterator Helper]");
        expect(() => helper.next.call({})).toThrow(TypeError);
    });

    test("take and drop limit the source, and take closes it at its limit", () => {
        const input = source(1, 2, 3, 4);
        expect(input.drop(1).take(2).toArray()).toEqual([2, 3]);
        expect(input.closed).toBe(1);
        expect(source(1, 2).drop(Infinity).toArray()).toEqual([]);
        for (const limit of [NaN, -1, 2 ** 53]) {
            const rejected = source(1);
            expect(() => rejected.take(limit)).toThrow(RangeError);
            expect(rejected.closed).toBe(1);
            expect(rejected.steps).toBe(0);
        }
    });

    test("flatMap reads iterables and closes the inner and outer iterators", () => {
        expect(source(1, 2).flatMap(value => [value, value * 2]).toArray()).toEqual([1, 2, 2, 4]);
        expect(() => source(1).flatMap(() => "text").next()).toThrow(TypeError);
        const inner = source("a", "b");
        const outer = source(1, 2);
        const helper = outer.flatMap(() => inner);
        helper.next();
        expect(helper.return()).toEqual({ value: undefined, done: true });
        expect([inner.closed, outer.closed]).toEqual([1, 1]);
        helper.return();
        expect(outer.closed).toBe(1);
    });

    test("consumers stop early and close the source, also after an error", () => {
        const found = source(1, 2, 3);
        expect(found.find(value => value > 1)).toBe(2);
        expect([found.steps, found.closed]).toEqual([2, 1]);
        expect(source(1, 2).some(value => value > 1)).toBe(true);
        expect(source(1, 2).every(value => value > 1)).toBe(false);
        expect(source(1, 2, 3).reduce((sum, value) => sum + value)).toBe(6);
        expect(source(1, 2, 3).reduce((sum, value) => sum + value, 10)).toBe(16);
        expect(() => source().reduce(() => 0)).toThrow(TypeError);
        const failing = source(1, 2);
        expect(() => failing.forEach(() => { throw new RangeError(); })).toThrow(RangeError);
        expect(failing.closed).toBe(1);
        const unused = source(1);
        expect(() => unused.map(null)).toThrow(TypeError);
        expect(unused.closed).toBe(1);
    });

    test("chunks and windows group values", () => {
        expect(source(1, 2, 3).chunks(2).toArray()).toEqual([[1, 2], [3]]);
        expect(source(1, 2, 3).windows(2).toArray()).toEqual([[1, 2], [2, 3]]);
        expect(source(1, 2).windows(3).toArray()).toEqual([]);
        expect(source(1, 2).windows(3, "allow-partial").toArray()).toEqual([[1, 2]]);
        expect(() => source().chunks("2")).toThrow(TypeError);
        expect(() => source().chunks(0)).toThrow(RangeError);
    });

    test("includes and join read values without a callback", () => {
        expect(source(1, NaN, 2).includes(NaN)).toBe(true);
        expect(source(1, 2, 3).includes(1, 1)).toBe(false);
        expect(source(1, null, "x").join("-")).toBe("1--x");
        expect(source(1, 2).join()).toBe("1,2");
    });

    test("from wraps foreign iterators and returns inheriting ones", () => {
        let step = 0;
        const plain = { next: () => ({ value: ++step, done: step > 2 }) };
        const wrapped = Iterator.from(plain);
        expect(wrapped).not.toBe(plain);
        expect(wrapped.map(value => value * 2).toArray()).toEqual([2, 4]);
        expect(wrapped.return()).toEqual({ value: undefined, done: true });
        const own = source(1);
        expect(Iterator.from(own)).toBe(own);
        expect(Iterator.from("ab").toArray()).toEqual(["a", "b"]);
        expect(() => Iterator.from(5)).toThrow(TypeError);
    });

    test("concat, zip and zipKeyed combine iterables", () => {
        expect(Iterator.concat([1], new Set([2, 3])).toArray()).toEqual([1, 2, 3]);
        expect(() => Iterator.concat([1], source)).toThrow(TypeError);
        expect(Iterator.zip([[1, 2], ["a", "b", "c"]]).toArray()).toEqual([[1, "a"], [2, "b"]]);
        expect(Iterator.zip([[1], ["a", "b"]], { mode: "longest", padding: [0] }).toArray())
            .toEqual([[1, "a"], [0, "b"]]);
        const strict = Iterator.zip([[1], [2, 3]], { mode: "strict" });
        expect(strict.next().value).toEqual([1, 2]);
        expect(() => strict.next()).toThrow(TypeError);
        const row = Iterator.zipKeyed({ id: [7], name: ["x"] }).next().value;
        expect([Object.getPrototypeOf(row), row.id, row.name]).toEqual([null, 7, "x"]);
        const long = source(1, 2, 3);
        Iterator.zip([long, [1]]).toArray();
        expect(long.closed).toBe(1);
    });

    test("a running helper rejects reentry", () => {
        let helper;
        helper = source(1).map(() => helper.next());
        expect(() => helper.next()).toThrow(TypeError);
    });
});
