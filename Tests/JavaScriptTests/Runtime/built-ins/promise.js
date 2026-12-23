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
