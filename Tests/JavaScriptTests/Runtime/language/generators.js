#!/usr/bin/env -S js --test
describe("synchronous generators", () => {
    test("delegation forwards requests and preserves non-final result objects", () => {
        const trace = [];
        const first = { get value() { throw "unexpected read"; }, done: false };
        const inner = {
            [Symbol.iterator]() { return this; },
            next(value) {
                trace.push(["next", arguments.length, value]);
                return value === undefined ? first : { value, done: true };
            },
            throw(value) { trace.push(["throw", value]); return { value: 2 }; },
            return(value) { trace.push(["return", value]); return { value: 3 }; }
        };
        function* run() { return (yield* inner) + 1; }
        const it = run();
        expect(it.next(99)).toBe(first);
        inner.next = null;
        expect(it.throw("a").value).toBe(2);
        expect(it.return("b").value).toBe(3);
        expect(it.next(7)).toEqual({ value: 8, done: true });
        expect(trace).toEqual([["next", 1, undefined], ["throw", "a"], ["return", "b"], ["next", 1, 7]]);
    });

    test("nested native yield* observes patched Generator.prototype.next and reuses buffers", () => {
        function* walk(low, high) {
            if (low > high) return 0;
            const mid = (low + high) >> 1;
            const left = yield* walk(low, mid - 1);
            yield mid;
            return left + 1 + (yield* walk(mid + 1, high));
        }
        const collect = () => {
            const out = [];
            const g = walk(1, 31);
            let step = g.next();
            for (; !step.done; step = g.next()) out.push(step.value);
            return [out.length, step.value, out[0], out[out.length - 1]];
        };
        expect(collect()).toEqual([31, 31, 1, 31]);
        expect(collect()).toEqual([31, 31, 1, 31]);

        const proto = Object.getPrototypeOf(Object.getPrototypeOf(walk(1, 0)));
        const originalNext = proto.next;
        let patchedCalls = 0;
        proto.next = function (value) {
            patchedCalls++;
            return originalNext.call(this, value);
        };
        try {
            function* inner() { yield 10; return 20; }
            function* outer() { return (yield* inner()) + 5; }
            const g = outer();
            expect(g.next()).toEqual({ value: 10, done: false });
            expect(g.next()).toEqual({ value: 25, done: true });
            expect(patchedCalls >= 2).toBe(true);
        } finally {
            proto.next = originalNext;
        }
    });

    test("a missing throw closes the delegate and a final return unwinds the caller", () => {
        let closed = 0;
        const inner = {
            [Symbol.iterator]() { return this; },
            next() { return { value: 1 }; },
            return(value) { closed++; return { value: value + 1, done: true }; }
        };
        function* run() { yield* inner; return 99; }
        const a = run();
        a.next();
        expect(() => a.throw(5)).toThrow(TypeError);
        const b = run();
        b.next();
        expect(b.return(6)).toEqual({ value: 7, done: true });
        expect(closed).toBe(2);
        const c = run();
        c.next();
        delete inner.return;
        expect(c.return(8)).toEqual({ value: 8, done: true });
        inner.next = () => 3;
        expect(() => run().next()).toThrow(TypeError);
    });

    test("parameters are bound before the iterator is created", () => {
        const original = values.prototype;
        const replacement = Object.create(original);
        function* values({ n } = (values.prototype = replacement, { n: 4 })) {
            yield n;
        }
        const iterator = values();
        expect(Object.getPrototypeOf(iterator)).toBe(replacement);
        expect(iterator.next().value).toBe(4);
        const input = { n: 1 };
        const second = values(input);
        input.n = 2;
        expect(second.next().value).toBe(1);
        expect(() => values(null)).toThrow(TypeError);
        function* invalid(n = n) {}
        expect(() => invalid()).toThrow(ReferenceError);
    });

    test("only the suspended iterator can be resumed", () => {
        function* values() {
            expect(() => iterator.next()).toThrow(TypeError);
            yield 1;
            expect(() => iterator.return()).toThrow(TypeError);
            return 2;
        }
        const iterator = values();
        expect(() => iterator.next.call(Object.create(iterator))).toThrow(TypeError);
        expect(iterator.next().value).toBe(1);
        expect(iterator.next().value).toBe(2);
    });

    test("start lazily and retain yielded state", () => {
        let trace = [];
        function* values() {
            trace.push("start");
            const sent = yield 1;
            trace.push(sent);
            return 3;
        }
        const iterator = values();
        expect(trace).toEqual([]);
        expect(iterator.next()).toEqual({ value: 1, done: false });
        expect(iterator.next(2)).toEqual({ value: 3, done: true });
        expect(iterator.next()).toEqual({ value: undefined, done: true });
        expect(trace).toEqual(["start", 2]);
    });

    test("switch resumes a yielded subject, case test and body", () => {
        function* pick() {
            switch (yield "subject") {
            case yield "test": return yield "body";
            default: return "miss";
            }
        }
        const iterator = pick();
        expect(iterator.next().value).toBe("subject");
        expect(iterator.next(2).value).toBe("test");
        expect(iterator.next(2).value).toBe("body");
        expect(iterator.next(3)).toEqual({ value: 3, done: true });
    });

    test("throw and return run suspended finally blocks", () => {
        const trace = [];
        function* protected() {
            try {
                yield "first";
            } catch (error) {
                trace.push(error);
                yield "caught";
            } finally {
                trace.push("finally");
            }
        }
        const iterator = protected();
        expect(iterator.next()).toEqual({ value: "first", done: false });
        expect(iterator.throw("reason")).toEqual({ value: "caught", done: false });
        expect(iterator.return("stop")).toEqual({ value: "stop", done: true });
        expect(trace).toEqual(["reason", "finally"]);
    });

    test("return during a default closes nested iterators from the inside out", () => {
        const trace = [];
        function* items(tag, value) {
            try { yield value; } finally { trace.push(tag); }
        }
        function* read() {
            const [[n = yield 1]] = items("outer", items("inner"));
        }
        const iterator = read();
        expect(iterator.next().value).toBe(1);
        expect(iterator.return(5)).toEqual({ value: 5, done: true });
        expect(trace).toEqual(["inner", "outer"]);
    });

    test("constructor arguments and direct eval preserve skipped and taken defaults", () => {
        function* construct(input) {
            let x;
            return new Array(([x = yield 1] = input), ...[x]);
        }
        function* read(input) {
            let x, local = 7;
            return eval(([x = yield 1] = input, "local + x"));
        }
        expect(construct([7]).next().value).toEqual([[7], 7]);
        expect(read([2]).next().value).toBe(9);
        const make = construct([]), lookup = read([]);
        expect(make.next().value).toBe(1);
        expect(make.next(3).value).toEqual([[], 3]);
        expect(lookup.next().value).toBe(1);
        expect(lookup.next(4).value).toBe(11);
    });

    test("coercion surrounds a destructuring assignment in expression order", () => {
        function* run(input) {
            const trace = [], target = {};
            const key = { toString() { trace.push("key"); return "k"; } };
            let x;
            const first = { toString() { trace.push("template"); return "v"; } };
            target[key] = `${first}${([x = yield 2] = input, trace.push("value"), x)}`;
            return [trace, target.k];
        }
        expect(run([7]).next().value).toEqual([["template", "value", "key"], "v7"]);
        const pending = run([]);
        expect(pending.next().value).toBe(2);
        expect(pending.next(9).value).toEqual([["template", "value", "key"], "v9"]);
    });

    test("logical assignments store the right side only when selected", () => {
        function* run(input) {
            let x, a, b = 0, c = true;
            a ??= ([x = yield 1] = input);
            b ||= ([x = yield 2] = input);
            c &&= ([x = yield 3] = input);
            a ??= ([x = yield 4] = []);
            b ||= ([x = yield 5] = []);
            return [a === input, b === input, c === input, x];
        }
        expect(run([7]).next().value).toEqual([true, true, true, 7]);
        const pending = run([]);
        expect(pending.next().value).toBe(1);
        expect(pending.next().value).toBe(2);
        expect(pending.next().value).toBe(3);
        expect(pending.next(8).value).toEqual([true, true, true, 8]);
    });

    test("super and private references keep their receiver across pattern defaults", () => {
        class Base { read() { return this.value; } }
        class Derived extends Base {
            #items;
            *run(input) {
                let x;
                this.value = 7;
                const n = super.read(([x = yield 1] = input));
                super.items = ([x = yield 2] = input);
                this.#items = ([x = yield 3] = input);
                return [n, this.items === input, this.#items === input, x];
            }
        }
        expect(new Derived().run([9]).next().value).toEqual([7, true, true, 9]);
        const pending = new Derived().run([]);
        expect(pending.next().value).toBe(1);
        expect(pending.next().value).toBe(2);
        expect(pending.next().value).toBe(3);
        expect(pending.next(5).value).toEqual([7, true, true, 5]);
    });

    test("return continues through a yielding finally block", () => {
        function* protected() {
            try {
                yield "body";
            } finally {
                yield "cleanup";
            }
        }
        const iterator = protected();
        expect(iterator.next()).toEqual({ value: "body", done: false });
        expect(iterator.return("result")).toEqual({ value: "cleanup", done: false });
        expect(iterator.next()).toEqual({ value: "result", done: true });
    });

    test("loops retain bindings and do not recurse for untaken yields", () => {
        function* values() {
            for (let index = 0; index < 3; index++) {
                yield index;
            }
            for (let index = 0; index < 2000; index++) {
                if (false) yield index;
            }
            return "done";
        }
        const iterator = values();
        expect(iterator.next()).toEqual({ value: 0, done: false });
        expect(iterator.next()).toEqual({ value: 1, done: false });
        expect(iterator.next()).toEqual({ value: 2, done: false });
        expect(iterator.next()).toEqual({ value: "done", done: true });
    });

    test("strict mode remains active after a yield", () => {
        function* assign(target) {
            "use strict";
            yield undefined;
            target.value = 1;
        }
        const iterator = assign(Object.freeze({}));
        iterator.next();
        expect(() => iterator.next()).toThrow(TypeError);
    });

    test("terminal errors do not revive the last yielded result", () => {
        function* broken() {
            yield "before";
            throw "failure";
        }
        const iterator = broken();
        expect(iterator.next()).toEqual({ value: "before", done: false });
        expect(() => iterator.next()).toThrow();
        expect(iterator.next()).toEqual({ value: undefined, done: true });
        let thrown;
        try {
            iterator.throw("later");
        } catch (error) {
            thrown = error;
        }
        expect(thrown).toBe("later");
    });

    test("generator expressions and methods create independent iterators", () => {
        const object = { *values() { yield 1; } };
        class Counter { *values() { yield 2; } }
        const expression = function* () { yield 3; };
        expect([object.values().next().value, new Counter().values().next().value, expression().next().value])
            .toEqual([1, 2, 3]);
        const iterator = object.values();
        expect(Object.getPrototypeOf(iterator)).toBe(object.values.prototype);
        expect(Object.hasOwn(object.values.prototype, "constructor")).toBe(false);
        expect(iterator.constructor).toBe(Object.getPrototypeOf(expression));
        expect(iterator[Symbol.iterator]()).toBe(iterator);
        expect(() => new expression()).toThrow(TypeError);
    });

    test("inline nested yield* forwards sent values, return, throw, finally, and patched methods", () => {
        // Sent values propagate down a multi-level inline yield* chain.
        function* leaf(n) {
            const a = yield n;
            const b = yield a + 1;
            return b * 2;
        }
        function* mid(n) { return (yield* leaf(n)) + 3; }
        function* top(n) { return (yield* mid(n)) + 4; }
        const g1 = top(10);
        expect(g1.next()).toEqual({ value: 10, done: false });
        expect(g1.next(20)).toEqual({ value: 21, done: false });
        expect(g1.next(5)).toEqual({ value: 17, done: true });

        // Abrupt return unwinds finally blocks from innermost to outermost through inline yield*.
        const log = [];
        function* fLeaf() {
            try { yield "in-leaf"; } finally { log.push("leaf-finally"); }
        }
        function* fMid() {
            try { yield* fLeaf(); } finally { log.push("mid-finally"); }
        }
        function* fTop() {
            try { yield* fMid(); } finally { log.push("top-finally"); }
        }
        const g2 = fTop();
        expect(g2.next()).toEqual({ value: "in-leaf", done: false });
        expect(g2.return("stopped")).toEqual({ value: "stopped", done: true });
        expect(log).toEqual(["leaf-finally", "mid-finally", "top-finally"]);

        // Throw propagates into inline yield* leaf and can be caught there or in an ancestor.
        function* tLeaf(catchIt) {
            try {
                yield "ready";
            } catch (e) {
                if (catchIt) {
                    yield "caught:" + e;
                    return "recovered";
                }
                throw "rethrown:" + e;
            }
        }
        function* tOuter(catchIt) {
            try {
                return yield* tLeaf(catchIt);
            } catch (e) {
                return "outer-caught:" + e;
            }
        }
        const g3 = tOuter(true);
        expect(g3.next()).toEqual({ value: "ready", done: false });
        expect(g3.throw("err")).toEqual({ value: "caught:err", done: false });
        expect(g3.next()).toEqual({ value: "recovered", done: true });

        const g4 = tOuter(false);
        expect(g4.next()).toEqual({ value: "ready", done: false });
        expect(g4.throw("err2")).toEqual({ value: "outer-caught:rethrown:err2", done: true });

        // Exception thrown before first yield in an inline leaf unwinds to ancestor catch.
        function* throwImmediate() { throw "sync-boom"; }
        function* wrapThrow() {
            try { yield* throwImmediate(); } catch (e) { return "got:" + e; }
        }
        expect(wrapThrow().next()).toEqual({ value: "got:sync-boom", done: true });

        // Inline yield* child delegating to an array and to a custom non-final result object.
        const customRes = { value: "raw", done: false };
        const customIter = {
            [Symbol.iterator]() { return this; },
            calls: 0,
            next() { return this.calls++ === 0 ? customRes : { value: "done", done: true }; }
        };
        function* innerArray() { yield* [10, 20]; return yield* customIter; }
        function* outerArray() { return yield* innerArray(); }
        const g5 = outerArray();
        expect(g5.next()).toEqual({ value: 10, done: false });
        expect(g5.next()).toEqual({ value: 20, done: false });
        expect(g5.next()).toBe(customRes);
        expect(g5.next()).toEqual({ value: "done", done: true });

        // Patched function.prototype.return on a suspended inline yield* is observed lazily on return().
        function* patchedChild() { yield 1; yield 2; }
        function* patchedParent() { return yield* patchedChild(); }
        const origReturn = patchedChild.prototype.return;
        let sawPatchedReturn = false;
        patchedChild.prototype.return = function (v) {
            sawPatchedReturn = true;
            return { value: "patched:" + v, done: true };
        };
        try {
            const g6 = patchedParent();
            expect(g6.next()).toEqual({ value: 1, done: false });
            expect(g6.return("x")).toEqual({ value: "patched:x", done: true });
            expect(sawPatchedReturn).toBe(true);
        } finally {
            if (origReturn === undefined) delete patchedChild.prototype.return;
            else patchedChild.prototype.return = origReturn;
        }

        // Re-entering a running outer generator from inside an inline delegate throws TypeError.
        let runningOuter;
        function* reenterLeaf() {
            expect(() => runningOuter.next()).toThrow(TypeError);
            yield "ok";
        }
        function* reenterOuter() { yield* reenterLeaf(); }
        runningOuter = reenterOuter();
        expect(runningOuter.next()).toEqual({ value: "ok", done: false });
        expect(runningOuter.next()).toEqual({ value: undefined, done: true });
    });
});
