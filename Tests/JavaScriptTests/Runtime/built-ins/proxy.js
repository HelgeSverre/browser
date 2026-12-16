describe("Proxy", () => {
    test("inherited reads keep the original receiver, membership and deletion reach the target", () => {
        const trace = [];
        const target = { kept: 1 };
        const proxy = new Proxy(target, {
            get(object, key, receiver) {
                trace.push(["get", key, receiver === child]);
                return Reflect.get(object, key, receiver);
            },
            has(object, key) {
                trace.push(["has", key]);
                return key in object;
            },
            deleteProperty(object, key) {
                trace.push(["delete", key]);
                return delete object[key];
            }
        });
        const child = Object.create(proxy);
        expect(child.kept).toBe(1);
        expect("kept" in proxy).toBe(true);
        expect(delete proxy.kept).toBe(true);
        expect("kept" in target).toBe(false);
        expect(trace).toEqual([["get", "kept", true], ["has", "kept"], ["delete", "kept"]]);
    });

    test("fixed properties constrain reported values and enumeration", () => {
        const target = Object.defineProperty({}, "fixed", { value: 7 });
        const proxy = new Proxy(target, {
            get() { return 8; },
            ownKeys() { return ["fixed", "extra"]; }
        });
        expect(() => proxy.fixed).toThrow(TypeError);
        expect(Reflect.ownKeys(proxy)).toEqual(["fixed", "extra"]);
        expect(Object.keys(proxy)).toEqual([]);
        expect(() => Object.keys(new Proxy({}, { ownKeys() { return [1]; } }))).toThrow(TypeError);
    });

    test("calls and construction dispatch to different traps", () => {
        const callable = new Proxy(function (n) { return n; }, {
            apply(fn, self, args) { return fn(args[0]) * 2; },
            construct(fn, args) { return { made: args[0] }; }
        });
        expect(typeof callable).toBe("function");
        expect(callable(4)).toBe(8);
        expect(new callable(5).made).toBe(5);
    });

    test("array detection and reads reject revoked proxies", () => {
        const record = Proxy.revocable([42], {});
        expect(Array.isArray(record.proxy)).toBe(true);
        record.revoke();
        expect(() => Array.isArray(record.proxy)).toThrow(TypeError);
        expect(() => record.proxy[0]).toThrow(TypeError);
    });
});
