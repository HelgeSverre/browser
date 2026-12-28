describe("destructuring and iteration", () => {
    test("patterns apply defaults, rest, and nested bindings", () => {
        const [first, , third = 3, ...rest] = [1, 2, undefined, 4, 5];
        const { x, y: { z = 7 } = {}, ...others } = { x: 1, p: 2, q: 3 };
        let a;
        let b;
        [a, b] = [1, 2];
        [b, a] = [a, b];
        ({ a = 9, c: b } = { c: 4 });
        expect([first, third, rest.length, x, z, Object.keys(others).join(), a, b])
            .toEqual([1, 3, 2, 1, 7, "p,q", 9, 4]);
    });

    test("pattern defaults and computed keys use ordinary literal rules", () => {
        let x, y, z;
        [x = [...[1], 2]] = [];
        ({y = {...{a: 3}, b: 4}} = {});
        for ({[[...[], "k"]]: {z = 5}} of [{k: {}}]) {}
        expect([x, y, z]).toEqual([[1, 2], {a: 3, b: 4}, 5]);
        [{__proto__: (x), __proto__: y}] = [{["__proto__"]: 6}];
        expect([x, y]).toEqual([6, 6]);
    });

    test("a super property can receive an element or object rest", () => {
        const receiver = {
            *assign() {
                [super.first] = [1];
                ({...super[yield "key"]} = {next: 2});
            },
        };
        const assignment = receiver.assign();
        expect(assignment.next().value).toBe("key");
        expect(assignment.next("rest").done).toBe(true);
        expect([receiver.first, receiver.rest.next]).toEqual([1, 2]);
    });

    test("parameter patterns, spread, and iterators preserve values", () => {
        function pair({ a }, [b]) { return a + b; }
        function defaults(a, b = a + 1, ...more) { return [a, b, more.length, defaults.length]; }
        const total = [];
        for (const [key, value] of [[1, 2], [3, 4]]) total.push(key * value);
        expect([pair({ a: 1 }, [2]), defaults(1), defaults(1, 2, 3, 4),
            Math.max(...[1, 5, 3], ..."42"), [..."ab", ...[1]].join(""), total.join("")])
            .toEqual([3, [1, 2, 0, 1], [1, 2, 2, 1], 5, "ab1", "212"]);
    });

    test("iterator close runs for break and destructuring", () => {
        let closed = 0;
        const iterable = {
            [Symbol.iterator]() {
                return {
                    next() { return { value: 1, done: false }; },
                    return() { closed++; return {}; },
                };
            },
        };
        for (const value of iterable) break;
        const [first] = iterable;
        expect([first, closed, [..."a\u{1F600}b"].map(value => value.length).join("")])
            .toEqual([1, 2, "121"]);
        expect(() => { const [value] = null; }).toThrow(TypeError);
        expect(() => (function (first = second, second) {})()).toThrow(ReferenceError);
    });
});

describe("classes", () => {
    test("inheritance preserves super, static constructors, and new.target", () => {
        class Animal {
            constructor(name) { this.name = name; }
            speak() { return `${this.name} makes a sound`; }
            static create(name) { return new this(name); }
            get upper() { return this.name.toUpperCase(); }
        }
        class Dog extends Animal {
            constructor(name) { super(name); this.kind = new.target.name; }
            speak() { return `${super.speak()}, woof`; }
        }
        const dog = Dog.create("Rex");
        function Target() { return new.target === Target; }
        expect([dog.speak(), dog.kind, dog.upper, dog instanceof Animal, Dog.length,
            Object.getPrototypeOf(Dog) === Animal, new Target() instanceof Target, Target()])
            .toEqual(["Rex makes a sound, woof", "Dog", "REX", true, 1, true, true, false]);
        class ArrayChild extends Array {}
        const child = new ArrayChild();
        child.push(1, 2);
        expect([child.length, child instanceof ArrayChild]).toEqual([2, true]);
        class CustomError extends Error {}
        expect(() => { throw new CustomError("message"); }).toThrow(CustomError);
        const object = { __proto__: { value() { return 1; } }, value() { return super.value() + 1; } };
        expect(object.value()).toBe(2);
        expect(() => { class Uncallable {} Uncallable(); }).toThrow(TypeError);
        expect(() => { class Parent {} class MissingSuper extends Parent { constructor() { this.value = 1; } } new MissingSuper(); })
            .toThrow(ReferenceError);
        expect(() => { BeforeDeclaration; class BeforeDeclaration {} }).toThrow(ReferenceError);
    });

    test("fields, private names, and static blocks observe initialization order", () => {
        const order = [];
        class Counter {
            #count = (order.push("field"), 1);
            step = 2;
            static #made = 0;
            static { order.push("static"); }
            constructor() { order.push("constructor"); Counter.#made++; }
            #bump() { return this.#count += this.step; }
            get #twice() { return this.#count * 2; }
            next() { return [this.#bump(), this.#twice]; }
            static owns(value) { return #count in value; }
            static made() { return Counter.#made; }
        }
        class Child extends Counter { extra = this.step + 1; }
        const child = new Child();
        expect([child.next(), Counter.made(), Counter.owns(child), Counter.owns({}),
            child.extra, Object.keys(child).join(), order.join()])
            .toEqual([[3, 6], 1, true, false, 3, "step,extra", "static,field,constructor"]);
    });

    test("derived super calls, polymorphic field adds, and instanceof preserve semantics", () => {
        class Base {
            label = "base";
            constructor(value) { this.value = value; }
        }
        class First extends Base {
            constructor(value) { super(value); this.label = "first"; }
        }
        class Second extends Base {}
        let total = 0;
        let last = null;
        for (let i = 0; i < 64; i++) {
            const stale = { prev: last };
            const a = new First(i);
            const b = new Second(i + 1);
            last = stale;
            total += a.value + b.value + a.label.length + b.label.length;
            if (!(a instanceof Base) || !(b instanceof Base) || (a instanceof Second)) {
                throw new Error("unexpected instanceof result");
            }
        }
        expect(total).toBe(64 * 63 + 64 + 64 * 9);
        class NonUndefinedReturn extends Base {
            constructor(value) { super(value); return 42; }
        }
        expect(() => new NonUndefinedReturn(1)).toThrow(TypeError);
        const BoundFirst = First.bind(null);
        expect(new First(3) instanceof BoundFirst).toBe(true);
        const nullProto = Object.create(null);
        expect(nullProto instanceof Base).toBe(false);
        const Custom = { [Symbol.hasInstance](value) { return value === 7; } };
        expect([7 instanceof Custom, 8 instanceof Custom]).toEqual([true, false]);
    });
});
