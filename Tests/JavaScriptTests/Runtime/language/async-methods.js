describe("async methods", () => {
    test("object methods preserve their receiver across an await", () => {
        const object = {
            value: 3,
            async scale(factor) {
                const resolved = await Promise.resolve(factor);
                return this.value * resolved;
            },
            async ["computed"]() { return await this.scale(2); },
        };
        const trace = [];
        const pending = object.computed().then(value => trace.push("result:" + value));
        trace.push("after-call");
        expect(() => new object.scale()).toThrow(TypeError);
        return pending.then(() => expect(trace).toEqual(["after-call", "result:6"]));
    });

    test("class methods support static, computed, private, and super lookups", () => {
        class Parent {
            constructor(value) { this.value = value; }
            async describe() { return await Promise.resolve(this.value + " parent"); }
        }
        class Child extends Parent {
            static async create(value) { return await Promise.resolve(new this(value)); }
            async describe() { return (await super.describe()) + " child"; }
            async ["computed"]() { return await this.describe(); }
            async #private() { return await this.computed(); }
            read() { return this.#private(); }
        }
        expect(() => new Child.prototype.describe()).toThrow(TypeError);
        return Child.create("value").then(child => child.read()).then(value => expect(value).toBe("value parent child"));
    });

    test("a line break keeps async as an ordinary method name", () => {
        const object = {
            value: 7,
            async
            () { return this.value; },
        };
        expect(object.async()).toBe(7);
    });

    test("async declarations in switch clauses remain lexical", () => {
        expect(() => {
            switch (0) { default: async function hidden() {} }
            hidden;
        }).toThrow(ReferenceError);
    });
});
