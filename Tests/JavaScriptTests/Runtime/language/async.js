describe("async functions", () => {
    test("async functions inherit a distinct, non-callable prototype", () => {
        async function declared() {}
        const proto = Object.getPrototypeOf(declared);
        const Async = proto.constructor;
        expect(typeof AsyncFunction).toBe("undefined");
        expect([typeof proto, Async.name, Async.length]).toEqual(["object", "AsyncFunction", 1]);
        expect(Object.getPrototypeOf(Async)).toBe(Function);
        expect(Object.getPrototypeOf(proto)).toBe(Function.prototype);
        expect(Object.getOwnPropertyDescriptor(proto, "constructor").writable).toBe(false);
        for (const fn of [declared, async () => {}, { async run() {} }.run, Async()]) {
            expect(Object.getPrototypeOf(fn)).toBe(Async.prototype);
            expect(Object.prototype.toString.call(fn)).toBe("[object AsyncFunction]");
            expect("prototype" in fn).toBe(false);
            expect(() => new fn()).toThrow(TypeError);
        }
    });

    test("dynamic async functions parse parameters and body separately and use global scope", () => {
        const Async = Object.getPrototypeOf(async function () {}).constructor;
        const localMarker = 4;
        expect(() => Async("await", "")).toThrow(SyntaxError);
        expect(() => Async("/*", "*/ ) {")).toThrow(SyntaxError);
        expect(() => Async("x) { if (true", "}")).toThrow(SyntaxError);
        expect(() => Async("return await;")).toThrow(SyntaxError);
        class Derived extends Async {}
        const add = new Derived("n", "extra = 2", "return [typeof localMarker, (await n) + extra]");
        expect(add instanceof Derived).toBe(true);
        expect([add.name, add.length]).toEqual(["anonymous", 1]);
        const result = add(Promise.resolve(5));
        expect(result instanceof Promise).toBe(true);
        return Promise.all([result, Async("throw 3")().then(() => "resolved", reason => reason)])
            .then(values => expect(values).toEqual([["undefined", 7], 3]));
    });

    test("await resumes in Promise-job order and preserves the receiver", () => {
        const trace = [];
        async function increment(value) {
            trace.push("start:" + value);
            const resolved = await Promise.resolve(value);
            trace.push("resume:" + resolved);
            return resolved + 1;
        }
        const promise = increment(4);
        trace.push("after-call");
        return Promise.all([
            promise.then(value => trace.push("result:" + value)),
            (async value => await value * 2)(Promise.resolve(3)).then(value => trace.push("arrow:" + value)),
            (async source => {
                if (await source.ready) return (await source.value).render();
                return "not-ready";
            })({
                ready: Promise.resolve(true),
                value: Promise.resolve({ render() { return "member"; } })
            }).then(value => trace.push("branch:" + value))
        ]).then(() => {
            expect(trace).toEqual([
                "start:4", "after-call", "resume:4", "result:5", "arrow:6", "branch:member"
            ]);
        });
    });

    test("object literals convert awaited keys before values and install properties in order", () => {
        const trace = [];
        const key = { toString() { trace.push("key"); return "count"; } };
        const base = { offset: 2 };
        async function make() {
            return {
                __proto__: base,
                get total() { return super.offset + this.count; },
                [await key]: await (trace.push("value"), 3),
                ...await { get extra() { trace.push("spread"); return 4; } },
                [await "sum"]() { return this.total + this.extra; }
            };
        }
        return make().then(object => {
            expect(trace).toEqual(["key", "value", "spread"]);
            expect(Object.keys(object)).toEqual(["total", "count", "extra", "sum"]);
            expect(object.sum.name).toBe("sum");
            expect(object.sum()).toBe(9);
        });
    });

    test("a failed object key or rejected value skips subsequent initializers", () => {
        const trace = [];
        const badKey = { toString() { throw "bad key"; } };
        function reject() { trace.push("value"); return Promise.reject("bad value"); }
        async function make(key) {
            return {
                [await key]: await reject(),
                later: trace.push("later")
            };
        }
        return Promise.all([make(badKey).catch(e => e), make("x").catch(e => e)]).then(reasons => {
            expect(reasons).toEqual(["bad key", "bad value"]);
            expect(trace).toEqual(["value"]);
        });
    });

    test("awaited declarations bind patterns in order in the enclosing scopes", () => {
        async function read(source) {
            var total = 1;
            {
                const { values, step = 2 } = await source, [first, second = first + step] = values;
                var total, [amount = second] = await [];
                total += amount;
            }
            return [total, amount, typeof first];
        }
        return Promise.all([read(Promise.resolve({ values: [3] })), read({ values: [2, 8] })])
            .then(results => expect(results).toEqual([[6, 5, "undefined"], [9, 8, "undefined"]]));
    });

    test("pattern keys, getters and lazy defaults resume once in binding order", async () => {
        const trace = [];
        const key = { toString() { trace.push("key"); return "items"; } };
        const source = {
            get items() { trace.push("get"); return [3]; },
            get extra() { trace.push("rest"); return 4; }
        };
        const {
            [await key]: [x = await trace.push("skipped"), y = await (trace.push(x), x + 2)],
            ...rest
        } = await source;
        expect(trace).toEqual(["key", "get", 3, "rest"]);
        expect([x, y, rest]).toEqual([3, 5, { extra: 4 }]);
        async function read(values) {
            let [a = await 2, b = await a, c = await c] = values;
            return [a, b, c];
        }
        expect(await read([undefined, undefined, 9])).toEqual([2, 2, 9]);
        expect(await read([]).catch(e => e.name)).toBe("ReferenceError");
    });

    test("a pending default keeps the iterator open until binding finishes or rejects", async () => {
        const trace = [];
        function* items() {
            try { trace.push("first"); yield; trace.push("next"); yield 4; }
            finally { trace.push("close"); }
        }
        async function read(input) {
            const [x = await input, y] = items();
            return [x, y];
        }
        const result = read(3);
        expect(trace).toEqual(["first"]);
        expect(await result).toEqual([3, 4]);
        expect(await read(Promise.reject("failed")).catch(e => e)).toBe("failed");
        expect(trace).toEqual(["first", "next", "close", "first", "close"]);
    });

    test("destructuring assignments keep the target and return the original source", async () => {
        const first = {}, second = {}, source = {};
        let target = first;
        const result = ({ [await "k"]: target[await (target = second, "value")] = await 7 } = source);
        expect(result).toBe(source);
        expect([first.value, second.value]).toEqual([7, undefined]);
        let n;
        expect([...([n = await 3] = [5]), n]).toEqual([5, 5]);
    });

    test("for-in resumes pattern defaults without revisiting deleted or inherited keys", async () => {
        const source = { __proto__: { a: 3, c: 4 }, a: 1, b: 2 };
        const entries = [];
        for (const key in source) {
            const [value = await key] = key === "a" ? [7] : [];
            delete source.b;
            entries.push([key, value]);
        }
        expect(entries).toEqual([["a", 7], ["c", "c"]]);
    });

    test("delete resolves a computed reference without reading the property", async () => {
        for (const input of [[7], []]) {
            const target = { get x() { throw "read"; } };
            let name;
            delete target[([name = await 3] = input, "x")];
            expect([name, "x" in target]).toEqual([input.length ? 7 : 3, false]);
        }
    });

    test("rejection skips binding and a throwing default closes the iterator before rejecting", () => {
        const trace = [];
        const items = {
            [Symbol.iterator]() { return this; },
            next() { return { value: undefined }; },
            return() { trace.push("close"); throw "close failed"; }
        };
        function fail() { trace.push("default"); throw "binding failed"; }
        async function read(source) {
            let [value = fail()] = await source, later = trace.push("later");
        }
        return Promise.all([read(Promise.reject("rejected")).catch(e => e), read(items).catch(e => e)])
            .then(reasons => {
                expect(reasons).toEqual(["rejected", "binding failed"]);
                expect(trace).toEqual(["default", "close"]);
            });
    });

    test("rejections, thenables, captured assignment references and rejected member bases resume correctly", () => {
        const trace = [];
        const target = { value: 1 };
        function reference() { trace.push("reference"); return target; }
        async function rejected() { await Promise.reject("reason"); }
        async function adopted() { return await { then(resolve) { resolve("thenable"); } }; }
        async function add() { reference().value += await Promise.resolve(2); return target.value; }
        async function member() {
            try { return (await Promise.reject("base"))[reference()]; } catch (reason) { return reason; }
        }
        return rejected().catch(reason => trace.push("reject:" + reason))
            .then(() => adopted())
            .then(value => trace.push("adopt:" + value))
            .then(() => add())
            .then(value => trace.push("sum:" + value))
            .then(() => member())
            .then(value => trace.push("member:" + value))
            .then(() => {
            expect(trace).toEqual(["reject:reason", "adopt:thenable", "reference", "sum:3", "member:base"]);
            });
    });

    test("expressions and parameter initialization failures return promises", () => {
        const expression = async function (value) { return await value; };
        async function defaults(value = missing) { return value; }
        return expression(Promise.resolve("expression"))
            .then(value => {
                expect(value).toBe("expression");
                return defaults();
            })
            .then(
                () => { throw new Error("expected rejection"); },
                error => expect(error.name).toBe("ReferenceError")
            );
    });

    test("awaited try, catch, and finally preserve the final completion", () => {
        const trace = [];
        async function caught() {
            try {
                await Promise.reject({ message: "reason" });
            } catch ({ [await "message"]: error }) {
                trace.push(error);
                return await Promise.resolve("caught");
            } finally {
                trace.push(await Promise.resolve("finally"));
            }
        }
        async function overridden() {
            try {
                return await Promise.resolve("try");
            } finally {
                return await Promise.resolve("finally");
            }
        }
        return caught()
            .then(value => trace.push(value))
            .then(() => overridden())
            .then(value => {
                expect(trace).toEqual(["reason", "finally", "caught"]);
                expect(value).toBe("finally");
            });
    });

    test("switch awaits tests in order, remembers default and falls through in one scope", () => {
        async function pick(value) {
            const trace = [];
            function mark(n) { trace.push(n); return n; }
            switch (await mark(value)) {
            case await mark(1): return trace;
            default: trace.push("default");
            case await mark(2): const n = await mark(4);
            case mark(3): trace.push(n); break;
            }
            trace.push("done");
            return trace;
        }
        return Promise.all([pick(1), pick(2), pick("2")]).then(results => {
            expect(results).toEqual([
                [1, 1],
                [2, 1, 2, 4, 4, "done"],
                ["2", 1, 2, 3, "default", 4, 4, "done"]
            ]);
        });
    });

    test("switch evaluates the subject outside the case scope and propagates abrupt tests", () => {
        async function pick(value) {
            switch (await value) {
            case 1: let value = 2; return await value;
            case await value: return "unreachable";
            }
        }
        async function reject() {
            switch (1) {
            default: return "unreachable";
            case await Promise.reject("stopped"): break;
            }
        }
        return Promise.all([pick(1), pick(0).catch(e => e.name), reject().catch(e => e)])
            .then(results => expect(results).toEqual([2, "ReferenceError", "stopped"]));
    });

    test("switch consumes only its own break after suspension", () => {
        async function run() {
            const trace = [];
            outer: for (let i = 0; i < 4; i++) {
                switch (await i) {
                case 0: continue outer;
                case 1: break;
                default: break outer;
                }
                trace.push(i);
            }
            return trace;
        }
        return run().then(trace => expect(trace).toEqual([1]));
    });

    test("awaited loop bodies retain control flow and iteration bindings", () => {
        const callbacks = [];
        async function collect() {
            let sum = 0;
            for (let index = 0; index < 4; index++) {
                if (await Promise.resolve(index === 1)) continue;
                callbacks.push(() => index);
                sum += await Promise.resolve(index);
                if (index === 3) break;
            }
            return sum;
        }
        async function functionScoped() {
            {
                var value = await Promise.resolve("visible");
            }
            return value;
        }
        async function strictAssignment() {
            "use strict";
            await Promise.resolve();
            undeclared = 1;
        }
        return collect().then(sum => {
            expect(sum).toBe(5);
            expect(callbacks[0]() + callbacks[2]()).toBe(3);
            return functionScoped();
        }).then(value => {
            expect(value).toBe("visible");
            return strictAssignment();
        }).then(
            () => { throw new Error("expected rejection"); },
            error => expect(error.name).toBe("ReferenceError")
        );
    });

    test("for-await prefers the async iterator and awaits only its next result", async () => {
        const value = Promise.resolve(7);
        const trace = [];
        function source() {
            trace.push("source");
            return {
                [Symbol.iterator]() { throw "wrong iterator"; },
                [Symbol.asyncIterator]() {
                    let count = 0;
                    return {
                        get next() {
                            trace.push("next");
                            return async function () {
                                if (count++) return { done: true, get value() { throw "done"; } };
                                return { value };
                            };
                        },
                        return() { throw "already done"; }
                    };
                }
            };
        }
        let async;
        for await (async of source()) trace.push(async === value);
        expect(trace).toEqual(["source", "next", true]);
        const broken = { [Symbol.asyncIterator]: 0, [Symbol.iterator]() { throw "fallback"; } };
        try { for await (async of broken) {} }
        catch (error) { trace.push(error.name); }
        expect(trace[3]).toBe("TypeError");
    });

    test("for-await unwraps synchronous yields and resumes each binding in its own scope", async () => {
        const read = [];
        const items = [Promise.resolve([1]), [2], [], [4]];
        outer: for await (const [value = await 3] of await items) {
            if (value === 2) continue outer;
            read.push(() => value);
        }
        expect(read.map(get => get())).toEqual([1, 3, 4]);
        const trace = [];
        function* rows(value) {
            try { yield value; }
            finally { trace.push("closed"); }
        }
        const invalid = Promise.resolve(1);
        Object.defineProperty(invalid, "constructor", { get() { throw "invalid"; } });
        for (const value of [Promise.reject("failed"), invalid]) {
            try { for await (var row of rows(value)) trace.push(row); }
            catch (error) { trace.push(error); }
        }
        expect(trace).toEqual(["closed", "failed", "closed", "invalid"]);
    });

    test("for-await preserves the enclosing with scope across steps", async () => {
        const target = { items: [1, 2], total: 0 };
        with (target) { for await (const item of items) total += item; }
        expect(target.total).toBe(3);
    });

    test("continuing an outer loop waits for the synchronous iterator's return value", async () => {
        const trace = [];
        const items = {
            [Symbol.asyncIterator]: null,
            [Symbol.iterator]() { return this; },
            next() { return { value: 1 }; },
            return() { return { value: Promise.resolve().then(() => trace.push("closed")) }; }
        };
        outer: for (let i = 0; i < 2; i++) {
            trace.push(i);
            for await (const item of items) continue outer;
        }
        expect(trace).toEqual([0, "closed", 1, "closed"]);
    });

    test("for-await waits for close and keeps a pending throw ahead of close errors", async () => {
        const trace = [];
        const items = {
            [Symbol.asyncIterator]() { return this; },
            next() { return { value: [] }; },
            async return() { await 0; trace.push("closed"); throw "close"; }
        };
        async function consume(fail) {
            for await (const [item = await (fail ? Promise.reject("binding") : 1)] of items) {
                trace.push(item);
                break;
            }
        }
        for (const fail of [false, true]) await consume(fail).catch(error => trace.push(error));
        expect(trace).toEqual([1, "closed", "close", "closed", "binding"]);
    });

    test("for-await validates results and closes only after a successful step", async () => {
        let closed = 0;
        async function first(result) {
            const items = {
                [Symbol.asyncIterator]() { return this; },
                next() { return result; },
                return() { closed++; return Promise.resolve(0); }
            };
            for await (let item of items) return item;
        }
        expect(await first(Promise.reject("next")).catch(e => e)).toBe("next");
        expect(await first(0).catch(e => e.name)).toBe("TypeError");
        expect(closed).toBe(0);
        expect(await first({ value: 9 }).catch(e => e.name)).toBe("TypeError");
        expect(closed).toBe(1);
    });

    test("for-of resumes each iteration with its own bindings", () => {
        async function collect(items) {
            const read = [];
            outer: for (const [value = await 4] of await items) {
                if (await (value === 2)) continue outer;
                read.push(() => value);
            }
            return read.map(get => get());
        }
        return Promise.all([collect([]), collect([[1], [2], [], [3]])]).then(results => {
            expect(results).toEqual([[], [1, 4, 3]]);
        });
    });

    test("for-of closes after suspension and preserves the original rejection", () => {
        const trace = [];
        const reason = {};
        const items = {
            [Symbol.iterator]() { return this; },
            next() { trace.push("next"); return { value: 7 }; },
            return() { trace.push("close"); throw "close failed"; }
        };
        async function consume(fail) {
            for (const value of items) {
                trace.push(await value);
                if (fail) await Promise.reject(reason);
                break;
            }
        }
        return consume(false).catch(error => error).then(error => {
            expect(error).toBe("close failed");
            return consume(true).catch(error => error);
        }).then(error => {
            expect(error).toBe(reason);
            expect(trace).toEqual(["next", 7, "close", "next", 7, "close"]);
        });
    });

    test("conditionally suspended loops stay iterative and honor abrupt completion", () => {
        async function conditionalLoop() {
            let count = 0;
            while (count < 2048) {
                if (false) await Promise.resolve();
                count++;
            }
            return count;
        }
        async function doBreak() {
            let count = 0;
            do {
                if (false) await Promise.resolve();
                count++;
                break;
            } while (true);
            return count;
        }
        async function initialized() {
            for (let count = await Promise.resolve(0); count < 2; count++) {
                if (false) await Promise.resolve();
            }
            return "done";
        }
        async function lateAwait() {
            let count = 0;
            for (const value of "x".repeat(2048)) {
                if (++count === 2048) await value;
            }
            return count;
        }
        return conditionalLoop()
            .then(value => {
                expect(value).toBe(2048);
                return doBreak();
            })
            .then(value => {
                expect(value).toBe(1);
                return initialized();
            })
            .then(value => {
                expect(value).toBe("done");
                return lateAwait();
            })
            .then(value => expect(value).toBe(2048));
    });

    test("flat values before a late await resume without recursive growth", () => {
        const prefix = "0,".repeat(512);
        const sequence = eval("(async function () { return (" + prefix + "await Promise.resolve(7)); })()");
        const array = eval("(async function () { return [" + prefix + "await Promise.resolve(9)]; })()");
        const arguments = eval("(async function () { function last() { return arguments[arguments.length - 1]; } return last(" + prefix + "await Promise.resolve(11)); })()");
        return Promise.all([sequence, array, arguments]).then(values => {
            expect(values[0]).toBe(7);
            expect(values[1][512]).toBe(9);
            expect(values[2]).toBe(11);
        });
    });

    test("strict assignments after suspension reject consistently", () => {
        async function assignProperty() {
            "use strict";
            const object = Object.freeze({ value: 1 });
            object.value = await Promise.resolve(2);
        }
        return assignProperty().then(
            () => { throw new Error("expected rejection"); },
            error => expect(error.name).toBe("TypeError")
        );
    });

    test("optional chains preserve awaited ordering and method receivers", () => {
        let keys = 0;
        const object = {
            value: 3,
            method(delta) { return this.value + delta; }
        };
        async function access() {
            return (await Promise.resolve(object))?.[await Promise.resolve("value")];
        }
        async function skip() {
            return null?.[await Promise.resolve(++keys)];
        }
        async function call() {
            return (await Promise.resolve(object))?.method(await Promise.resolve(4));
        }
        return Promise.all([access(), skip(), call()]).then(values => {
            expect(values[0]).toBe(3);
            expect(values[1]).toBe(undefined);
            expect(values[2]).toBe(7);
            expect(keys).toBe(0);
        });
    });
});
