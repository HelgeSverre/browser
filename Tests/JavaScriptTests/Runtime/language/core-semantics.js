describe("objects and exceptions", () => {
    test("constructors, accessors, prototypes, and receiver binding", () => {
        function Point(x) { this.x = x; }
        Point.prototype.double = function () { return this.x * 2; };
        const point = new Point(21);
        expect(point.double()).toBe(42);
        expect(point instanceof Point).toBe(true);
        expect(point.constructor === Point).toBe(true);
        expect(Object.getPrototypeOf(point) === Point.prototype).toBe(true);

        const object = { get value() { return 7; }, set value(next) { this.other = next; } };
        object.value = 3;
        expect(object.value + object.other).toBe(10);
        expect(Object.prototype.toString.call([])).toBe("[object Array]");
        expect(Object.prototype.toString.call(null)).toBe("[object Null]");
    });

    test("catch and finally observe abrupt completions", () => {
        let trace = "";
        try { throw 1; } catch (error) { trace += error; } finally { trace += "f"; }
        expect(trace).toBe("1f");
        expect(tryMissing()).toBe("ReferenceError");
        expect(tryNullProperty()).toBe(true);
        expect(returnFromFinally()).toBe(2);
        expect(() => { throw new TypeError("boom"); }).toThrow(TypeError);

        function tryMissing() {
            try { missing; } catch (error) { return error instanceof ReferenceError && error.name; }
        }
        function tryNullProperty() {
            try { null.x; } catch (error) { return error.constructor === TypeError; }
        }
        function returnFromFinally() {
            try { return 1; } finally { return 2; }
        }
    });
});

describe("strict mode and bindings", () => {
    test("strict mode changes assignment, receiver binding, and frozen writes", () => {
        undeclared = 1;
        expect(undeclared).toBe(1);
        expect(() => eval("'use strict'; undeclaredAgain = 1")).toThrow(ReferenceError);
        expect(function loose() { return this === undefined; }()).toBe(false);
        expect(function strict() { "use strict"; return this === undefined; }()).toBe(true);
        expect(010).toBe(8);

        const frozen = Object.freeze({ value: 1 });
        frozen.value = 2;
        expect(frozen.value).toBe(1);
        expect(() => { "use strict"; Object.freeze({ value: 1 }).value = 2; }).toThrow(TypeError);
    });

    test("var hoisting and lexical bindings have distinct lifetimes", () => {
        const seen = typeof later + typeof hoisted;
        var later = 1;
        function hoisted() {}
        expect(seen).toBe("undefinedfunction");

        let value = 1;
        { let value = 2; expect(value).toBe(2); }
        expect(value).toBe(1);
        expect(() => { early; let early = 1; }).toThrow(ReferenceError);
        expect(() => { typeof early; let early = 1; }).toThrow(ReferenceError);
        const fixed = 1;
        expect(() => { fixed = 2; }).toThrow(TypeError);

        const callbacks = [];
        for (let index = 0; index < 3; index++) callbacks.push(() => index);
        expect(callbacks[0]() + callbacks[2]()).toBe(2);
    });
});

describe("statement evaluation", () => {
    test("typeof keeps the binding even if an unscopables getter deletes the property", () => {
        const value = 1;
        const target = { value: true, get [Symbol.unscopables]() { delete this.value; } };
        with (target) {
            expect(typeof value).toBe("undefined");
            target.value = 2;
            expect(() => { "use strict"; return typeof value; }).toThrow(ReferenceError);
        }
    });

    test("switch, labels, loops, with, and comma expressions", () => {
        let result = "";
        switch (2) {
        case 1: result += "a";
        case 2: result += "b";
        case 3: result += "c"; break;
        default: result += "d";
        }
        expect(result).toBe("bc");

        let count = loopCount();
        expect(count).toBe(3);
        let index = 0;
        do { index++; } while (index < 5);
        expect(index).toBe(5);

        const keys = [];
        for (const key in { b: 1, a: 2, 1: 3 }) keys.push(key);
        expect(keys.join()).toBe("1,b,a");
        const target = { value: 4 };
        with (target) { value = 5; }
        expect(target.value).toBe(5);
        expect((1, 2, 3)).toBe(3);

        function loopCount() {
            let count = 0;
            outer: for (let first = 0; first < 3; first++) {
                for (let second = 0; second < 3; second++) {
                    if (second === 1) continue outer;
                    count++;
                }
            }
            return count;
        }
    });

    test("statement positions distinguish expressions from declarations", () => {
        function strictBlockScope() { "use strict"; let a = 1; { let a = 2; } return a; }
        expect(strictBlockScope()).toBe(1);
        expect(eval("var let = 1; if (true) let\n{ let = 2; }\nlet")).toBe(2);
        expect(eval("label: function declared() { return 3; } declared()")).toBe(3);

        const result = eval("var ran = false; function f() { ran = true; } try { f() = 1; } catch (e) { ran && e.name; }");
        expect(result).toBe("ReferenceError");
    });
});
