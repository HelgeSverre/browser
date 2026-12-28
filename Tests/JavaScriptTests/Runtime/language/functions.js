#!/usr/bin/env -S js --test
test("function declarations, expressions and arrows capture the surrounding scope", () => {
    function withOffset(offset) {
        function add(value) { return value + offset; }
        const twice = function (value) { return value * 2; };
        return value => twice(add(value));
    }
    const sum = (left, right) => left + right;
    expect(withOffset(3)(7)).toBe(20);
    expect(withOffset(4)(sum(3, 5))).toBe(24);
});

test("function source includes nested declarations and exact original spelling", () => {
    function /* 🪶 */ outer(π) {
        return function  (x) { return π + x; };
    }
    const original = "function /* 🪶 */ outer(π) {\n        return function  (x) { return π + x; };\n    }";
    expect(outer.toString()).toBe(original);
    expect(outer(1).toString()).toBe("function  (x) { return π + x; }");
    expect(eval("(" + outer.toString() + ")")(2)(3)).toBe(5);
    const source = "async /* gap */ function* items( ) {\r\n yield 'é';\r\n}";
    expect(eval("(" + source + ")").toString()).toBe(source);
});

test("concise arrows end at their final token even after lexical lookahead", () => {
    const pattern = (x => /a+/gi /* outside */);
    const format = async (x) => `(${x})` /* outside */;
    expect(pattern.toString()).toBe("x => /a+/gi");
    expect(format.toString()).toBe("async (x) => `(${x})`");
});

test("class constructors include the whole class and methods start after static", () => {
    class Box { constructor() {} static async *['list']() {} }
    expect(Box.toString()).toBe("class Box { constructor() {} static async *['list']() {} }");
    expect(Box.list.toString()).toBe("async *['list']() {}");
    expect((class extends Box {}).toString()).toBe("class extends Box {}");
    const obj = { get /* note */ size() { return 1; } };
    expect(Object.getOwnPropertyDescriptor(obj, "size").get.toString()).toBe("get /* note */ size() { return 1; }");
});

test("function stringification avoids name getters and keeps native callables opaque", () => {
    const fn = Function("a", "return a;");
    const bound = fn.bind(null);
    const name = Object.getOwnPropertyDescriptor(Math.abs, "name");
    try {
        for (const value of [fn, bound, Math.abs]) {
            Object.defineProperty(value, "name", { get() { throw new Error("name read"); } });
        }
        expect(fn.toString()).toBe("function anonymous(a\n) {\nreturn a;\n}");
        expect(bound.toString().includes("[native code]")).toBe(true);
        expect(Math.abs.toString()).toBe("function abs() { [native code] }");
    } finally {
        Object.defineProperty(Math.abs, "name", name);
    }
    expect(() => Function.prototype.toString.call({})).toThrow(TypeError);
});

test("continue advances a for loop and break exits it", () => {
    let sum = 0;
    for (let i = 0; i < 10; i++) {
        if (i === 7) break;
        if (i % 2 === 0) continue;
        sum += i;
    }
    expect(sum).toBe(9);
    let count = 0;
    while (count < 3) count += 1;
    expect(count).toBe(3);
});

test("loop closures keep independent per-iteration bindings across repeated array recycling", () => {
    let total = 0;
    for (let round = 0; round < 6; round++) {
        const closures = [];
        for (let i = 0; i < 120; i++) closures.push(() => i + round);
        for (let i = 0; i < closures.length; i++) total += closures[i]();
    }
    expect(total).toBe(6 * (119 * 120 / 2) + (0 + 1 + 2 + 3 + 4 + 5) * 120);
});
