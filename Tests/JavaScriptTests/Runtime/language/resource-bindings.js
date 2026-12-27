describe("resource declarations", () => {
    test("a block captures each method once and releases resources on return", () => {
        const trace = [];
        function open(id) {
            return { id, get [Symbol.dispose]() {
                trace.push("get " + id);
                return function () { trace.push(this.id); };
            } };
        }
        function read() {
            using a = open("a");
            { using b = open("b"), c = open("c"); return c.id; }
        }
        expect(read()).toBe("c");
        expect(trace).toEqual(["get a", "get b", "get c", "c", "b", "a"]);
    });

    test("using is contextual and declarations require a lexical scope and named bindings", () => {
        for (const source of [
            "using x = null", "{ using x; }", "{ using x = null, {} = {}; }",
            "{ using x = null; var x; }", "if (true) using x = null;",
            "switch (0) { default: using x = null; }", "for (using x in {}) {}",
            "for (using x = null of []) {}", "async () => { await\nusing x = null; }",
            "async () => { await using x = null, [] = []; }"
        ]) {
            expect(() => eval(source)).toThrow(SyntaxError);
        }
        let using = [];
        using[0] = 1;
        using
        using[1] = 2;
        const of = [using];
        for (using of of[0]) {}
        expect(using).toBe(2);
        for (using of = null;;) { expect(of).toBe(null); break; }
        expect(() => { using x = x; }).toThrow(ReferenceError);
        expect(() => { using x = null; x = undefined; }).toThrow(TypeError);
        expect(() => { using x = 1; }).toThrow(TypeError);
    });

    test("iteration resources are released before iterator close and loop resources live until exit", () => {
        const trace = [];
        const make = id => ({ id, [Symbol.dispose]() { trace.push("end " + id); } });
        function* items() {
            try { yield make("a"); yield make("b"); }
            finally { trace.push("closed"); }
        }
        let n = 0;
        outer: for (using x = make("loop"); n < 2; n++) {
            if (!n) continue outer;
            for (using y of items()) {
                trace.push(y.id);
                if (y.id === "a") continue;
                break outer;
            }
        }
        expect(trace).toEqual(["a", "end a", "b", "end b", "closed", "end loop"]);
    });

    test("a failed initializer releases earlier bindings and preserves nested errors", () => {
        const fail = id => ({ [Symbol.dispose]() { throw id; } });
        let caught;
        try { for (using a = fail(1), b = fail(2), c = {};;) {} }
        catch (e) { caught = e; }
        expect(caught instanceof SuppressedError).toBe(true);
        expect(caught.error).toBe(1);
        expect(caught.suppressed.error).toBe(2);
        expect(caught.suppressed.suppressed instanceof TypeError).toBe(true);
    });

    test("a generator keeps resources across yield and releases them on return", () => {
        const trace = [];
        function* read() {
            using x = { [Symbol.dispose]() { trace.push("close"); } };
            yield 2;
        }
        const it = read();
        expect(it.next().value).toBe(2);
        expect(trace).toEqual([]);
        expect(it.return(4).value).toBe(4);
        expect(trace).toEqual(["close"]);
    });

    test("asynchronous disposal awaits each resource and ignores a sync fallback result", async () => {
        const trace = [];
        const make = id => ({
            async [Symbol.asyncDispose]() { await 0; trace.push(id); },
            [Symbol.dispose]() { throw "wrong method"; }
        });
        async function read() {
            await using first = make("first");
            for (await using outer = make("loop");;) {
                for await (await using item of [make("a"), make("b")]) {
                    trace.push("body");
                    await 0;
                }
                break;
            }
            await using last = { [Symbol.dispose]() {
                trace.push("last");
                return { then() { throw "unexpected then"; } };
            } };
            return 7;
        }
        expect(await read()).toBe(7);
        expect(trace).toEqual(["body", "a", "body", "b", "loop", "last", "first"]);
    });

    test("an evaluated null await using introduces a job boundary before synchronous disposal", async () => {
        const trace = [];
        async function read() {
            using a = { [Symbol.dispose]() { trace.push("disposed"); } };
            await using b = null;
            trace.push("body");
        }
        const done = read();
        trace.push("caller");
        await done;
        expect(trace).toEqual(["body", "caller", "disposed"]);
    });

    test("rejected async disposal suppresses a pending throw across suspension", async () => {
        async function read() {
            await using resource = { [Symbol.asyncDispose]() { return Promise.reject("cleanup"); } };
            throw "body";
        }
        const failure = await read().catch(e => e);
        expect(failure instanceof SuppressedError).toBe(true);
        expect([failure.error, failure.suppressed]).toEqual(["cleanup", "body"]);
    });

    test("using an iterator calls return and awaits asynchronous finalizers", async () => {
        const trace = [];
        function* sync() {
            try { yield 1; } finally { trace.push("sync"); }
        }
        async function* asyncItems() {
            try { yield 2; } finally { await 0; trace.push("async"); }
        }
        {
            using first = sync();
            await using second = asyncItems();
            expect(first.next().value).toBe(1);
            expect((await second.next()).value).toBe(2);
        }
        expect(trace).toEqual(["async", "sync"]);
    });

    test("a stack disposes in reverse order, once, and hands its resources over", () => {
        const trace = [];
        const stack = new DisposableStack();
        const resource = { [Symbol.dispose]() { trace.push(this === resource); } };
        expect(stack.use(resource)).toBe(resource);
        expect(stack.use(null)).toBe(null);
        expect(stack.adopt("a", value => { trace.push(value); })).toBe("a");
        expect(stack.defer(function () { "use strict"; trace.push(this); })).toBe(undefined);
        const moved = stack.move();
        expect(stack.disposed).toBe(true);
        expect(() => stack.defer(() => {})).toThrow(ReferenceError);
        stack.dispose();
        expect(trace).toEqual([]);
        { using owner = moved; expect(owner.disposed).toBe(false); }
        moved.dispose();
        expect(moved.disposed).toBe(true);
        expect(trace).toEqual([undefined, "a", true]);
        expect(DisposableStack.prototype[Symbol.dispose]).toBe(DisposableStack.prototype.dispose);
        expect(() => new DisposableStack().use({})).toThrow(TypeError);
        expect(() => DisposableStack()).toThrow(TypeError);
        expect(() => DisposableStack.prototype.dispose.call(new AsyncDisposableStack())).toThrow(TypeError);
    });

    test("a stack runs every disposal and nests the errors", () => {
        const stack = new DisposableStack();
        const trace = [];
        stack.defer(() => { throw 1; });
        stack.defer(() => { trace.push("between"); });
        stack.defer(() => { throw 2; });
        let caught;
        try { stack.dispose(); } catch (error) { caught = error; }
        expect(caught instanceof SuppressedError).toBe(true);
        expect([caught.error, caught.suppressed].join()).toBe("1,2");
        expect(trace).toEqual(["between"]);
    });

    test("an async stack awaits each disposal before the next", async () => {
        const trace = [];
        const stack = new AsyncDisposableStack();
        stack.use({ [Symbol.dispose]() { trace.push("sync"); } });
        stack.use({ async [Symbol.asyncDispose]() { await null; trace.push("async"); } });
        stack.adopt("b", async value => { await null; trace.push(value); });
        stack.defer(async () => { await null; throw "late"; });
        let reason;
        await stack.disposeAsync().catch(error => { reason = error; });
        expect(reason).toBe("late");
        expect(trace).toEqual(["b", "async", "sync"]);
        expect(await stack.disposeAsync()).toBe(undefined);
        let rejected = false;
        await AsyncDisposableStack.prototype.disposeAsync.call({}).catch(error => { rejected = error instanceof TypeError; });
        expect(rejected).toBe(true);
    });
});
