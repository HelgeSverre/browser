describe("Promise", () => {
    test("thenables resolve once and reactions run in queue order", () => {
        const trace = [];
        const task = new Promise(resolve => resolve({
            then(resolve, reject) {
                resolve({ then(done) { done("thenable"); } });
                reject("late");
            }
        }))
            .then(value => { trace.push(value); return value + "!"; })
            .finally(() => trace.push("finally"))
            .then(value => trace.push(value));
        Promise.reject("rejection").catch(value => trace.push(value));
        expect(trace).toEqual([]);
        return task.then(() => {
            expect(trace).toEqual(["rejection", "thenable", "finally", "thenable!"]);
        });
    });

    test("all gets resolve once and closes the iterator on abrupt completion", () => {
        const trace = [];
        function Receiver(executor) {
            executor(value => trace.push("fulfilled"), reason => trace.push(reason));
        }
        Object.defineProperty(Receiver, "resolve", {
            get() {
                trace.push("get resolve");
                return value => { trace.push(value); throw "resolver"; };
            }
        });
        const iterable = {
            [Symbol.iterator]() {
                trace.push("iterate");
                return {
                    next() { return { value: 1, done: false }; },
                    return() { trace.push("close"); return {}; }
                };
            }
        };
        Promise.all.call(Receiver, iterable);
        expect(trace).toEqual(["get resolve", "iterate", 1, "close", "resolver"]);
        expect(() => Promise.all.call({}, [])).toThrow(TypeError);
    });

    test("race and any adopt a nested thenable and ignore a later rejection", () => {
        const nested = { then(resolve) { resolve("adopted"); } };
        const source = { then(resolve, reject) { resolve(nested); reject("late"); } };
        const race = Promise.race([source]);
        const any = Promise.any([source, Promise.reject("other")]);
        return Promise.all([race, any]).then(values => expect(values).toEqual(["adopted", "adopted"]));
    });

    test("withResolvers creates a capability object and respects this constructor", () => {
        const methodDescriptor = Object.getOwnPropertyDescriptor(Promise, "withResolvers");
        expect(methodDescriptor).toEqual({
            value: Promise.withResolvers,
            writable: true,
            enumerable: false,
            configurable: true,
        });
        expect(Promise.withResolvers.length).toBe(0);
        expect(Promise.withResolvers.name).toBe("withResolvers");

        const fulfilled = Promise.withResolvers();
        expect(Object.getPrototypeOf(fulfilled)).toBe(Object.prototype);
        expect(Object.getOwnPropertyNames(fulfilled)).toEqual(["promise", "resolve", "reject"]);
        expect(fulfilled.promise instanceof Promise).toBe(true);
        for (const key of ["promise", "resolve", "reject"]) {
            expect(Object.getOwnPropertyDescriptor(fulfilled, key)).toEqual({
                value: fulfilled[key],
                writable: true,
                enumerable: true,
                configurable: true,
            });
        }
        fulfilled.resolve("ok");
        fulfilled.reject("ignored");

        const rejected = Promise.withResolvers();
        rejected.reject("err");
        rejected.resolve("ignored");

        class SubPromise extends Promise {}
        const sub = Promise.withResolvers.call(SubPromise);
        expect(sub.promise instanceof SubPromise).toBe(true);
        sub.resolve("sub");

        const customResolve = () => {};
        const customReject = () => {};
        let receivedExecutor;
        function Custom(executor) {
            receivedExecutor = executor;
            executor(customResolve, customReject);
        }
        const custom = Promise.withResolvers.call(Custom);
        expect(custom.promise instanceof Custom).toBe(true);
        expect(custom.resolve).toBe(customResolve);
        expect(custom.reject).toBe(customReject);
        expect(receivedExecutor.length).toBe(2);

        for (const receiver of [undefined, null, {}, () => {}]) {
            expect(() => Promise.withResolvers.call(receiver)).toThrow(TypeError);
        }
        function NonCallableResolve(executor) { executor(1, () => {}); }
        function NonCallableReject(executor) { executor(() => {}, 1); }
        function DoubleCall(executor) {
            executor(() => {}, () => {});
            executor(() => {}, () => {});
        }
        expect(() => Promise.withResolvers.call(NonCallableResolve)).toThrow(TypeError);
        expect(() => Promise.withResolvers.call(NonCallableReject)).toThrow(TypeError);
        expect(() => Promise.withResolvers.call(DoubleCall)).toThrow(TypeError);

        return Promise.all([
            fulfilled.promise,
            rejected.promise.catch(reason => "caught:" + reason),
            sub.promise,
        ]).then(values => expect(values).toEqual(["ok", "caught:err", "sub"]));
    });
});

test("AggregateError resolves prototype before message, cause, and errors iterator", () => {
    const order = [];
    const CustomTarget = (function () {}).bind();
    Object.defineProperty(CustomTarget, "prototype", {
        get() { order.push("prototype"); return AggregateError.prototype; }
    });
    const message = { toString() { order.push("message"); return "problem\uD800"; } };
    const options = { get cause() { order.push("cause"); return "root"; } };
    const errors = { [Symbol.iterator]() { order.push("errors"); return [1][Symbol.iterator](); } };
    const error = Reflect.construct(AggregateError, [errors, message, options], CustomTarget);
    expect(order).toEqual(["prototype", "message", "cause", "errors"]);
    expect(Object.getPrototypeOf(AggregateError)).toBe(Error);
    expect(error.message).toBe("problem\uD800");
    expect(error.cause).toBe("root");
    expect(error.errors).toEqual([1]);
    expect(Object.getOwnPropertyDescriptor(error, "errors")).toEqual({
        value: [1],
        writable: true,
        enumerable: false,
        configurable: true,
    });

    const abrupt = new Proxy({}, {
        has(target, key) {
            if (key === "cause") throw new RangeError("lookup");
            return false;
        }
    });
    expect(() => new AggregateError(errors, message, abrupt)).toThrow(RangeError);
    expect(order).toEqual(["prototype", "message", "cause", "errors", "message"]);
});

test("static Promise methods use the constructor they are called on", async () => {
    class Task extends Promise {}
    const pending = Promise.resolve(1);
    expect(Promise.try(() => pending)).toBe(pending);
    expect(Task.try(() => 1) instanceof Task).toBe(true);
    expect(Task.resolve(pending) instanceof Task).toBe(true);
    expect(await Promise.try((a, b) => a + b, 2, 3)).toBe(5);
    const reason = await Task.try(() => { throw new RangeError("no"); }).catch(error => error);
    expect(reason instanceof RangeError).toBe(true);
    expect(() => Promise.try.call(undefined, () => 1)).toThrow(TypeError);
});

describe("Promise fast paths preserve spec behavior", () => {
    test("patched Promise.prototype.then is observed by native combinators", async () => {
        const originalThen = Promise.prototype.then;
        const calls = [];
        Promise.prototype.then = function (onFulfilled, onRejected) {
            calls.push("then");
            return originalThen.call(this, onFulfilled, onRejected);
        };
        try {
            const values = await Promise.all([Promise.resolve(1), 2]);
            expect(values).toEqual([1, 2]);
            expect(calls.length > 0).toBe(true);
        } finally {
            Promise.prototype.then = originalThen;
        }
    });

    test("own then property on a native Promise bypasses the combinator fast path", async () => {
        const p = Promise.resolve(1);
        let sawOwnThen = false;
        p.then = function (onFulfilled, onRejected) {
            sawOwnThen = true;
            return Promise.prototype.then.call(this, () => onFulfilled(42), onRejected);
        };
        const values = await Promise.all([p, 2]);
        expect(sawOwnThen).toBe(true);
        expect(values).toEqual([42, 2]);
    });

    test("patched Promise.resolve is observed by native combinators", async () => {
        const originalResolve = Promise.resolve;
        const seen = [];
        let allPromise;
        let settledPromise;
        Promise.resolve = function (value) {
            seen.push(value);
            return originalResolve.call(this, typeof value === "number" ? value * 10 : value);
        };
        try {
            allPromise = Promise.all([1, 2]);
            settledPromise = Promise.allSettled([3]);
        } finally {
            Promise.resolve = originalResolve;
        }
        expect(await allPromise).toEqual([10, 20]);
        expect(await settledPromise).toEqual([{ status: "fulfilled", value: 30 }]);
        expect(seen).toEqual([1, 2, 3]);
    });

    test("subclassed Promise works across reject, try, and combinators", async () => {
        class Sub extends Promise {}
        const rejected = Sub.reject("boom");
        expect(rejected instanceof Sub).toBe(true);
        expect(await rejected.catch(r => "caught:" + r)).toBe("caught:boom");

        const all = Sub.all([1, Promise.resolve(2)]);
        // Sub.resolve wraps base Promise (extra tick), while Sub.resolve(8) settles immediately.
        const race = Sub.race([Promise.resolve(7), 8]);
        const settled = Sub.allSettled([Sub.reject("e"), 4]);
        const any = Sub.any([Promise.reject("x"), 9]);
        expect(all instanceof Sub).toBe(true);
        expect(race instanceof Sub).toBe(true);
        expect(settled instanceof Sub).toBe(true);
        expect(any instanceof Sub).toBe(true);
        expect(await all).toEqual([1, 2]);
        expect(await race).toBe(8);
        expect(await settled).toEqual([
            { status: "rejected", reason: "e" },
            { status: "fulfilled", value: 4 },
        ]);
        expect(await any).toBe(9);
    });

    test("combinators handle empty iterables, double-resolving thenables, and iterator close on throw", async () => {
        expect(await Promise.all([])).toEqual([]);
        expect(await Promise.allSettled([])).toEqual([]);
        const emptyAny = await Promise.any([]).catch(error => error);
        expect(emptyAny instanceof AggregateError).toBe(true);
        expect(emptyAny.errors).toEqual([]);

        const doubleThenable = {
            then(resolve) {
                resolve("first");
                resolve("second");
            }
        };
        expect(await Promise.all([doubleThenable, 2])).toEqual(["first", 2]);
        expect(await Promise.allSettled([doubleThenable, Promise.reject("r")])).toEqual([
            { status: "fulfilled", value: "first" },
            { status: "rejected", reason: "r" },
        ]);

        // Throwing inside a patched Promise.resolve closes the iterator and rejects the returned promise.
        const originalResolve = Promise.resolve;
        let closed = 0;
        const badIterable = {
            [Symbol.iterator]() {
                return {
                    next() { return { value: 1, done: false }; },
                    return() { closed++; return {}; }
                };
            }
        };
        Promise.resolve = function () { throw "resolver-boom"; };
        let closePromise;
        try {
            closePromise = Promise.all(badIterable);
        } finally {
            Promise.resolve = originalResolve;
        }
        expect(await closePromise.catch(r => r)).toBe("resolver-boom");
        expect(closed).toBe(1);

        // Overflowing multiple observers on the same pending promise preserves FIFO order.
        let release;
        const gate = new Promise(r => { release = r; });
        const order = [];
        const p1 = gate.then(v => { order.push("a:" + v); return v + 1; });
        const p2 = gate.then(v => { order.push("b:" + v); return v + 2; });
        const p3 = gate.then(v => { order.push("c:" + v); return v + 3; });
        release(10);
        expect(await Promise.all([p1, p2, p3])).toEqual([11, 12, 13]);
        expect(order).toEqual(["a:10", "b:10", "c:10"]);

        // Native Promise.any preserves index order even when later element rejects first.
        let rejectFirst, rejectSecond;
        const first = new Promise((_, r) => { rejectFirst = r; });
        const second = new Promise((_, r) => { rejectSecond = r; });
        const anyResult = Promise.any([first, second]).catch(e => e.errors);
        rejectSecond("second");
        rejectFirst("first");
        expect(await anyResult).toEqual(["first", "second"]);

        // Native Promise.all rejects with the first rejection to settle.
        const allReject = Promise.all([Promise.reject("r1"), Promise.reject("r2")]).catch(r => r);
        expect(await allReject).toBe("r1");
    });

    test("Promise.all respects patched Array.prototype.then when resolving", async () => {
        const original = Array.prototype.then;
        let saw = false;
        let p;
        Object.defineProperty(Array.prototype, "then", {
            configurable: true,
            value(resolve) {
                saw = true;
                resolve("intercepted");
            }
        });
        try {
            // Empty Promise.all resolves its result array immediately while Array.prototype.then is active.
            p = Promise.all([]);
            expect(saw).toBe(false);
        } finally {
            // Keep the cleanup synchronous once the thenable job has captured the `then` property.
            const restore = () => {
                if (original === undefined) delete Array.prototype.then;
                else Array.prototype.then = original;
            };
            Promise.resolve().then(restore);
        }
        const result = await p;
        expect(result).toBe("intercepted");
        expect(saw).toBe(true);
    });

    test("chained promise reactions preserve FIFO interleaving, errors, pass-through, and combinator checks", async () => {
        // Interleaved sibling chains must execute breadth-first (FIFO), never depth-first.
        const order = [];
        const a = Promise.resolve(1)
            .then(v => { order.push("a1:" + v); return v + 1; })
            .then(v => { order.push("a2:" + v); return v + 1; })
            .then(v => { order.push("a3:" + v); return v; });
        const b = Promise.resolve(10)
            .then(v => { order.push("b1:" + v); return v + 1; })
            .then(v => { order.push("b2:" + v); return v + 1; });
        expect(await Promise.all([a, b])).toEqual([3, 12]);
        expect(order).toEqual(["a1:1", "b1:10", "a2:2", "b2:11", "a3:3"]);

        // Enqueueing a sibling promise inside a chain step must run before the next chained hop.
        const midOrder = [];
        const chained = Promise.resolve(0)
            .then(v => {
                midOrder.push("step1");
                Promise.resolve().then(() => midOrder.push("sibling"));
                return v + 1;
            })
            .then(v => {
                midOrder.push("step2");
                return v + 1;
            })
            .then(null)
            .then(v => {
                midOrder.push("step3");
                return v + 1;
            });
        expect(await chained).toBe(3);
        expect(midOrder).toEqual(["step1", "sibling", "step2", "step3"]);

        // Long single-owner chain exercises pooling and error propagation mid-chain.
        let p = Promise.resolve(0);
        for (let i = 0; i < 64; i++) {
            p = p.then(x => {
                if (x === 32) throw "boom-32";
                return x + 1;
            });
        }
        expect(await p.catch(e => e)).toBe("boom-32");

        // Sparse arrays and patched Promise.prototype.constructor bypass direct combinator fast paths.
        const sparse = [1, , 3];
        expect(await Promise.all(sparse)).toEqual([1, undefined, 3]);

        const origCtor = Promise.prototype.constructor;
        let ctorReads = 0;
        Object.defineProperty(Promise.prototype, "constructor", {
            configurable: true,
            get() { ctorReads++; return origCtor; },
        });
        try {
            const p1 = Promise.resolve(5);
            expect(await Promise.all([p1, 6])).toEqual([5, 6]);
            expect(ctorReads > 0).toBe(true);
        } finally {
            Object.defineProperty(Promise.prototype, "constructor", {
                configurable: true,
                writable: true,
                value: origCtor,
            });
        }
    });
});
