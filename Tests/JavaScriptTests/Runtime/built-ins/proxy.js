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

    test("invariants hold after warm traps mutate or revoke the target", () => {
        const target = { x: 1, y: 2 };
        let mode = "plain";
        const { proxy, revoke } = Proxy.revocable(target, {
            get(t, k, r) {
                if (mode === "freeze") {
                    Object.defineProperty(t, k, { value: 9, writable: false, configurable: false });
                    t = null;
                    return 10;
                }
                if (mode === "revoke-fixed") {
                    Object.defineProperty(t, k, { value: 5, writable: false, configurable: false });
                    revoke();
                    t = null;
                    return 6;
                }
                return Reflect.get(t, k, r);
            },
            set(t, k, v) {
                if (mode === "freeze-set") {
                    Object.defineProperty(t, k, { value: 1, writable: false, configurable: false });
                    t = null;
                    return true;
                }
                if (mode === "reject") return false;
                if (mode === "truthy-obj") return {};
                if (mode === "falsy-str") return "";
                t[k] = v;
                return true;
            },
            has(t, k) {
                if (mode === "hide-fixed") {
                    Object.defineProperty(t, k, { value: 1, configurable: false });
                    t = null;
                    return false;
                }
                if (mode === "hide-nonext") {
                    Object.preventExtensions(t);
                    t = null;
                    return false;
                }
                if (mode === "show-nonext") return true;
                return k in t;
            }
        });

        // Warm up inline paths before triggering invariant checks.
        for (let i = 0; i < 10; i++) {
            proxy.x = i;
            expect(proxy.x).toBe(i);
            expect("x" in proxy).toBe(true);
            expect("missing" in proxy).toBe(false);
        }

        mode = "reject";
        expect(() => { "use strict"; proxy.x = 2; }).toThrow(TypeError);
        proxy.x = 2; // sloppy mode ignores false
        mode = "falsy-str";
        expect(() => { "use strict"; proxy.x = 2; }).toThrow(TypeError);
        mode = "truthy-obj";
        proxy.x = 2;

        mode = "freeze-set";
        expect(() => { proxy.x = 99; }).toThrow(TypeError);
        mode = "freeze";
        expect(() => proxy.x).toThrow(TypeError);
        mode = "hide-fixed";
        expect(() => ("x" in proxy)).toThrow(TypeError);
        mode = "hide-nonext";
        expect(() => ("y" in proxy)).toThrow(TypeError);
        mode = "show-nonext";
        expect("y" in proxy).toBe(true);
        mode = "revoke-fixed";
        expect(() => proxy.y).toThrow(TypeError);
        expect(() => proxy.x).toThrow(TypeError);
    });

    test("handler trap updates, receiver binding, scopes, and throws after warm-up", () => {
        const target = { a: 1, b: 2 };
        const handler = {
            tag: 10,
            get(t, k) {
                { const bonus = this.tag; return t[k] + bonus; }
            },
            set(t, k, v) {
                if (v < 0) throw new RangeError("neg");
                t[k] = v;
                return true;
            },
            has(t, k) {
                return k === "extra" || k in t;
            }
        };
        const proxy = new Proxy(target, handler);
        for (let i = 0; i < 10; i++) {
            proxy.a = i;
            expect(proxy.a).toBe(i + 10);
            expect("extra" in proxy).toBe(true);
        }
        expect(() => { proxy.a = -1; }).toThrow(RangeError);

        // Replace trap with getter on handler, then null (forwards), then non-callable.
        let getterCalls = 0;
        Object.defineProperty(handler, "get", {
            configurable: true,
            get() { getterCalls++; return (t, k) => t[k] * 3; }
        });
        expect(proxy.b).toBe(6);
        expect(getterCalls).toBe(1);

        Object.defineProperty(handler, "get", { value: null, writable: true, configurable: true });
        expect(proxy.b).toBe(2);

        handler.get = 42;
        expect(() => proxy.b).toThrow(TypeError);

        delete handler.has;
        Object.setPrototypeOf(handler, { has(t, k) { return k === "proto"; } });
        expect("proto" in proxy).toBe(true);
        expect("a" in proxy).toBe(false);
    });

    test("Reflect direct paths and string-keyed element access handle boundaries", () => {
        const sym = Symbol("s");
        const obj = { a: 1, "hé": 2, "0123456789abcd": 3, "": 4, [sym]: 5 };
        Object.defineProperty(obj, "ro", { value: 7, writable: false, configurable: false });
        let acc = 10;
        Object.defineProperty(obj, "prop", {
            get() { return this === recv ? acc + 1 : acc; },
            set(v) { acc = v * 2; },
            configurable: true
        });
        const recv = {};

        for (let i = 0; i < 10; i++) {
            expect(Reflect.get(obj, "a")).toBe(1);
            expect(Reflect.get(obj, "hé")).toBe(2);
            expect(Reflect.get(obj, "0123456789abcd")).toBe(3);
            expect(Reflect.get(obj, "")).toBe(4);
            expect(Reflect.get(obj, sym)).toBe(5);
            expect(Reflect.get(obj, "prop", recv)).toBe(acc + 1);
            expect(Reflect.has(obj, "a")).toBe(true);
            expect(Reflect.has(obj, "hé")).toBe(true);
            expect(Reflect.has(obj, "missing")).toBe(false);
            expect(Reflect.set(obj, "a", 1)).toBe(true);
            expect(Reflect.set(obj, "ro", 8)).toBe(false);
            expect(Reflect.set(obj, "a", 9, recv)).toBe(true);
            expect(recv.a).toBe(9);
            delete recv.a;
        }
        Reflect.set(obj, "prop", 20);
        expect(acc).toBe(40);

        const keys = ["a", "hé", "0123456789abcd", ""];
        for (const k of keys) {
            obj[k] = obj[k] + 10;
        }
        expect([obj.a, obj["hé"], obj["0123456789abcd"], obj[""]]).toEqual([11, 12, 13, 14]);
        expect(() => { "use strict"; const k = "ro"; obj[k] = 99; }).toThrow(TypeError);
    });
});
