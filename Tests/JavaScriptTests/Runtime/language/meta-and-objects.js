describe("symbols and object attributes", () => {
    test("symbols are unique keys and expose well-known protocol hooks", () => {
        const key = Symbol("k");
        const object = { [key]: 1, plain: 2 };
        const primitive = { [Symbol.toPrimitive](hint) { return hint; } };
        const Even = { [Symbol.hasInstance](value) { return value % 2 === 0; } };
        expect(typeof key).toBe("symbol");
        expect(object[key]).toBe(1);
        expect(Object.keys(object)).toEqual(["plain"]);
        expect(Object.getOwnPropertySymbols(object)).toEqual([key]);
        expect(key.toString()).toBe("Symbol(k)");
        expect(key.description).toBe("k");
        expect(Symbol.for("a") === Symbol.for("a")).toBe(true);
        expect(Symbol("a") === Symbol("a")).toBe(false);
        expect(`${primitive}`).toBe("string");
        expect(primitive + "").toBe("default");
        expect(4 instanceof Even).toBe(true);
        expect(Object.prototype.toString.call({ [Symbol.toStringTag]: "Tagged" })).toBe("[object Tagged]");
        expect(() => Symbol() + "").toThrow(TypeError);
        expect(() => new Symbol()).toThrow(TypeError);
    });

    test("property descriptors and array length enforce integrity", () => {
        const object = {};
        Object.defineProperty(object, "value", { value: 1 });
        object.value = 2;
        delete object.value;
        const array = [1, 2, 3];
        array.length = 1;
        array[3] = 9;
        const descriptor = Object.getOwnPropertyDescriptor([], "length");
        expect(object.value).toBe(1);
        expect(Object.keys(object)).toEqual([]);
        expect(array.length).toBe(4);
        expect(array.join()).toBe("1,,,9");
        expect(descriptor.writable).toBe(true);
        expect(descriptor.enumerable).toBe(false);
        expect(descriptor.configurable).toBe(false);
        expect(() => Object.defineProperty(object, "value", { value: 2 })).toThrow(TypeError);
    });
});

describe("dynamic code", () => {
    test("direct eval uses local scope while indirect eval uses global scope", () => {
        globalThis.dynamicValue = 1;
        function readDirect() { const dynamicValue = 2; return eval("dynamicValue"); }
        function readIndirect() { const dynamicValue = 2; return (0, eval)("dynamicValue"); }
        expect([readDirect(), readIndirect(), new Function("a", "b", "return a + b")(2, 3)])
            .toEqual([2, 1, 5]);
    });

    test("sloppy eval declarations are deletable and respect lexical conflicts", () => {
        function evalDeclaration() { eval("var temporary = 1"); return delete temporary; }
        function localDeclaration() { var permanent = 1; return delete permanent; }
        function lexicalConflict() {
            let value;
            try { eval("var value"); } catch (error) { return error.name; }
        }
        expect([evalDeclaration(), localDeclaration(), lexicalConflict()])
            .toEqual([true, false, "SyntaxError"]);
    });
});

describe("dictionary, computed key, and symbol fast paths", () => {
    test("dictionary delete and for-in observe mid-loop mutations and descriptors", () => {
        const table = {};
        for (let i = 0; i < 64; i++) table["k" + i] = i;
        for (let i = 0; i < 64; i += 2) delete table["k" + i];
        table.k2 = 200;
        const seen = [];
        for (const key in table) {
            seen.push(key);
            if (key === "k1") {
                delete table.k3;
                Object.defineProperty(table, "k5", { enumerable: false });
            }
        }
        expect(seen.includes("k1")).toBe(true);
        expect(seen.includes("k2")).toBe(true);
        expect(seen.includes("k3")).toBe(false);
        expect(seen.includes("k5")).toBe(false);
        expect(seen.length).toBe(31);
        expect(table.k2).toBe(200);
        expect("k4" in table).toBe(false);

        const sealed = {};
        Object.defineProperty(sealed, "fixed", { value: 7, configurable: false });
        const fixedKey = "fixed";
        const sloppyDelete = (function () { return delete sealed[fixedKey]; })();
        const strictDelete = (function () {
            "use strict";
            try { delete sealed[fixedKey]; return "ok"; } catch (error) { return error.name; }
        })();
        expect([sloppyDelete, strictDelete, sealed.fixed]).toEqual([false, "TypeError", 7]);
    });

    test("packed element writes respect inherited non-writable data and setters", () => {
        const proto = {};
        Object.defineProperty(proto, "ro", { value: 1, writable: false });
        let setterCalls = 0;
        Object.defineProperty(proto, "acc", { set(value) { setterCalls += value; } });
        const child = Object.create(proto);
        const keyRo = "ro";
        const keyAcc = "acc";
        child[keyRo] = 9;
        child[keyAcc] = 5;
        expect(child.ro).toBe(1);
        expect(Object.hasOwn(child, "ro")).toBe(false);
        expect(setterCalls).toBe(5);
        expect(Object.hasOwn(child, "acc")).toBe(false);
    });

    test("long computed string keys work across insertion, overwrite, and deletion", () => {
        const map = {};
        const keys = [];
        for (let i = 0; i < 40; i++) {
            const key = "long_computed_property_key_" + i;
            keys.push(key);
            map[key] = i;
        }
        for (let i = 0; i < 40; i++) map[keys[i]] += 100;
        for (let i = 0; i < 40; i += 2) delete map[keys[i]];
        let sum = 0;
        for (let i = 1; i < 40; i += 2) sum += map[keys[i]];
        expect(sum).toBe(2400);
        expect(map[keys[0]]).toBe(undefined);
    });

    test("constant-returning symbol hooks obey redefinition and primitive coercion", () => {
        const tag = Symbol("tag");
        const proto = { [tag]: 10 };
        const box = Object.create(proto);
        Object.defineProperty(box, Symbol.toStringTag, {
            get() { return "Alpha"; },
            configurable: true,
        });
        Object.defineProperty(box, Symbol.toPrimitive, {
            value() { return 4; },
            configurable: true,
        });
        expect(box[tag]).toBe(10);
        expect(box[Symbol("missing")]).toBe(undefined);
        expect(box * 3).toBe(12);
        expect(Object.prototype.toString.call(box)).toBe("[object Alpha]");

        Object.defineProperty(box, Symbol.toStringTag, {
            get() { return "Beta"; },
            configurable: true,
        });
        Object.defineProperty(box, Symbol.toPrimitive, {
            value() { return 7; },
            configurable: true,
        });
        expect(box * 3).toBe(21);
        expect(Object.prototype.toString.call(box)).toBe("[object Beta]");

        const nullish = { [Symbol.toPrimitive]() { return null; } };
        expect(nullish + 1).toBe(1);
        const flag = { [Symbol.toPrimitive]() { return true; } };
        expect(flag + 1).toBe(2);
        const unset = { [Symbol.toPrimitive]() { return undefined; } };
        expect(Number.isNaN(unset + 1)).toBe(true);
    });
});
