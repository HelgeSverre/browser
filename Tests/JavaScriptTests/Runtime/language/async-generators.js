describe("async generators", () => {
    test("calls bind parameters now, start lazily and service requests in order", async () => {
        const trace = [];
        async function* values(x = trace.push("bind")) {
            trace.push("run");
            const sent = yield Promise.resolve(x);
            trace.push(sent);
            yield await (sent + 1);
            return { then(resolve) { resolve(9); } };
        }
        const it = values();
        expect(trace).toEqual(["bind"]);
        const first = it.next(8);
        const second = it.next(3);
        expect(first instanceof Promise).toBe(true);
        expect(trace).toEqual(["bind", "run"]);
        expect(await Promise.all([first, second, it.next(), it.next()])).toEqual([
            { value: 1, done: false }, { value: 4, done: false },
            { value: 9, done: true }, { value: undefined, done: true }
        ]);
        expect(trace).toEqual(["bind", "run", 3]);
    });

    test("a request made inside the generator waits for the current yield", async () => {
        let next;
        async function* values() {
            next = it.next(8);
            return yield;
        }
        const it = values();
        const first = it.next();
        expect(await first).toEqual({ value: undefined, done: false });
        expect(await next).toEqual({ value: 8, done: true });
    });

    test("return awaits its argument before unwinding through a suspended finally", async () => {
        async function* values() {
            try {
                yield 1;
            } finally {
                yield await 2;
            }
        }
        const it = values();
        const steps = [it.next(), it.return(Promise.resolve(3)), it.next()];
        expect(await Promise.all(steps)).toEqual([
            { value: 1, done: false }, { value: 2, done: false }, { value: 3, done: true }
        ]);
    });

    test("rejected operands and injected completions reach the active catch", async () => {
        async function* guarded() {
            try { yield Promise.reject(1); } catch (e) { yield e; }
            try { yield 2; } catch (e) { yield e; }
            try { yield 4; } catch (e) { yield e; }
            try { return Promise.reject(6); } catch (e) { return e; }
        }
        const it = guarded();
        const steps = [it.next(), it.next(), it.throw(3), it.next(), it.return(Promise.reject(5)), it.next()];
        const results = await Promise.all(steps);
        expect(results.map(r => r.value)).toEqual([1, 2, 3, 4, 5, 6]);
        expect(results[5].done).toBe(true);
    });

    test("closing before start skips the body and queues later requests behind return", async () => {
        async function* unused() { throw "started"; }
        const it = unused();
        const trace = [];
        const first = it.return(Promise.reject(1)).catch(e => trace.push(e));
        const second = it.throw(2).catch(e => trace.push(e));
        const third = it.next().then(r => trace.push(r.done));
        await Promise.all([first, second, third]);
        expect(trace).toEqual([1, 2, true]);
        expect(await unused().next().catch(e => e)).toBe("started");
    });

    test("functions and methods have distinct prototypes and validate receivers", async () => {
        const expression = async function* () { yield 1; };
        const object = { n: 2, async *["read"]() { yield this.n; } };
        class Box { static async *read() { yield 3; } }
        const proto = Object.getPrototypeOf(expression);
        const dynamic = proto.constructor("yield 4");
        expect(Object.getPrototypeOf(proto)).toBe(Function.prototype);
        expect(proto.constructor.name).toBe("AsyncGeneratorFunction");
        for (const fn of [expression, object.read, Box.read, dynamic]) {
            expect(Object.getPrototypeOf(fn)).toBe(proto);
            expect(Object.getPrototypeOf(fn.prototype)).toBe(proto.prototype);
            expect(() => new fn()).toThrow(TypeError);
        }
        const it = expression();
        expect(it[Symbol.asyncIterator]()).toBe(it);
        expect(it[Symbol.iterator]).toBe(undefined);
        const sync = (function* () {})();
        expect(() => sync.next.call(it)).toThrow(TypeError);
        expect(await it.next.call(sync).catch(e => e instanceof TypeError)).toBe(true);
        const results = await Promise.all([it.next(), object.read().next(), Box.read().next(), dynamic().next()]);
        expect(results.map(r => r.value)).toEqual([1, 2, 3, 4]);
    });

    test("the method prefix is ordered and cannot cross a line terminator", () => {
        for (const source of ["({ *async read() {} })", "({ async\n*read() {} })",
            "class C { *async read() {} }", "async function* read(await) {}",
            "async function* read(yield) {}"]) {
            expect(() => Function(source)).toThrow(SyntaxError);
        }
    });
});
