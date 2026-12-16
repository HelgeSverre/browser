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
