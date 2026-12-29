describe("array construction", () => {
    test("species constructors, flattening, and copy methods preserve their contracts", () => {
        class Stack extends Array {}
        const stack = Stack.from(new Set([3, 1, 2]), value => value * 2);
        const source = [3, 1, 2];
        expect(stack instanceof Stack).toBe(true);
        expect(stack.map(String) instanceof Stack).toBe(true);
        expect(stack.length).toBe(3);
        expect(stack[0]).toBe(6);
        expect(stack[1]).toBe(2);
        expect(stack[2]).toBe(4);
        const singleton = Stack.of(7);
        expect(singleton instanceof Stack).toBe(true);
        expect(singleton.length).toBe(1);
        expect(singleton[0]).toBe(7);
        expect([1, [2, [3, [4]]]].flat(2)).toEqual([1, 2, 3, [4]]);
        expect([1, 2].flatMap(value => [value, value])).toEqual([1, 1, 2, 2]);
        expect([1, 2, 3, 4, 5].copyWithin(1, 0, 3)).toEqual([1, 1, 2, 3, 5]);
        expect(source.toSorted()).toEqual([1, 2, 3]);
        expect(source).toEqual([3, 1, 2]);
        expect(source.with(-1, 9)).toEqual([3, 1, 9]);
        expect([1, 2, 3].findLast(value => value < 3)).toBe(2);
        expect(new Array(3).fill(0).at(-1)).toBe(0);
    });

    test("concat uses Symbol.isConcatSpreadable and grouping creates records", () => {
        const spreadable = { length: 2, 0: "a", 1: "b", [Symbol.isConcatSpreadable]: true };
        const groups = Object.groupBy([1, 2, 3], value => value % 2 ? "odd" : "even");
        expect([["x"].concat(spreadable, [1]), Object.keys(groups), Object.fromEntries([["a", 1]]).a])
            .toEqual([["x", "a", "b", 1], ["odd", "even"], 1]);
    });

    test("repeated grouping keeps null prototypes, long keys, indices, and independent buckets", () => {
        const longA = "a-group-key-longer-than-sixteen-bytes";
        const longB = "b-group-key-longer-than-sixteen-bytes";
        const sym = Symbol("g");
        const results = [];
        for (let i = 0; i < 40; i++) {
            const obj = Object.groupBy([0, 1, 2, 3, 4], x => {
                if (x === 0) return longA;
                if (x === 1) return longB;
                if (x === 2) return longA;
                if (x === 3) return "1";
                return sym;
            });
            expect(Object.getPrototypeOf(obj)).toBe(null);
            expect(obj[longA]).toEqual([0, 2]);
            expect(obj[longB]).toEqual([1]);
            expect(obj["1"]).toEqual([3]);
            expect(obj[sym]).toEqual([4]);
            const map = Map.groupBy([1, 2, 3], x => x & 1);
            expect(map.get(1)).toEqual([1, 3]);
            expect(map.get(0)).toEqual([2]);
            if (i === 0) results.push(obj, map);
        }
        // Earlier grouped results must remain intact after subsequent iterations recycle pools.
        expect(results[0][longA]).toEqual([0, 2]);
        expect(results[1].get(1)).toEqual([1, 3]);
    });

    test("isolated recursive closure groups reclaim cleanly while escaping closures stay live", () => {
        function singleSelf(n) {
            const alias = function self(k) {
                return k <= 0 ? 0 : 1 + alias(k - 1);
            };
            const alias2 = alias;
            return alias2(n);
        }
        function mutualPair(n) {
            function even(k) { return k === 0 ? true : odd(k - 1); }
            function odd(k) { return k === 0 ? false : even(k - 1); }
            return even(n) ? 1 : 0;
        }
        function mutualTriple(n) {
            let sum = 0;
            function a(k) { if (k > 0) { sum += 1; b(k - 1); } }
            function b(k) { if (k > 0) { sum += 2; c(k - 1); } }
            function c(k) { if (k > 0) { sum += 3; a(k - 1); } }
            a(n);
            return sum;
        }
        function localGroup(n) {
            const acc = [];
            const push = x => acc.push(x);
            function walk(k) {
                if (k <= 0) return;
                push(k);
                walk(k - 1);
            }
            walk(n);
            return acc.length;
        }
        function escapingGroup(n) {
            const acc = [];
            const push = x => acc.push(x);
            function walk(k) {
                if (k <= 0) return acc;
                push(k);
                return walk(k - 1);
            }
            return { walk, read: () => acc.slice() };
        }
        const escaped = escapingGroup(2);
        let total = 0;
        let pairTotal = 0;
        let tripleTotal = 0;
        let selfTotal = 0;
        for (let i = 0; i < 400; i++) {
            selfTotal += singleSelf(4);
            pairTotal += mutualPair(i % 6);
            tripleTotal += mutualTriple(6);
            total += localGroup(5);
        }
        expect(selfTotal).toBe(1600);
        expect(pairTotal).toBe(200);
        expect(tripleTotal).toBe(4800);
        expect(total).toBe(2000);
        expect(escaped.walk(3)).toEqual([3, 2, 1]);
        expect(escaped.read()).toEqual([3, 2, 1]);
    });
});

describe("TypedArray.from", () => {
    test("inherits from the abstract constructor and maps string elements with thisArg", () => {
        class Bytes extends Uint8Array {}
        const bytes = Bytes.from("AZ", function (letter, index) {
            return letter.charCodeAt(0) + this.offset + index;
        }, {offset: 1});
        expect(bytes instanceof Bytes).toBe(true);
        expect([bytes.length, bytes[0], bytes[1]]).toEqual([2, 66, 92]);
        expect(Object.getPrototypeOf(Uint8Array).from).toBe(Uint8Array.from);
        expect(Uint8Array.from.length).toBe(1);
    });

    test("collects iterators before construction but reads array-like elements during mapping", () => {
        const events = [];
        function Allocate(length) {
            events.push("allocate", length);
            return new Uint8Array(length + 1);
        }
        const source = {
            length: 2,
            get 0() { events.push("read"); return -1; },
            get 1() { events.push("read"); return 258; }
        };
        function map(value) {
            events.push("map");
            return value;
        }
        const bytes = Uint8Array.from.call(Allocate, source, map);
        expect(events).toEqual(["allocate", 2, "read", "map", "read", "map"]);
        expect([bytes.length, bytes[0], bytes[1]]).toEqual([3, 255, 2]);
        events.length = 0;
        source[Symbol.iterator] = Array.prototype.values;
        Uint8Array.from.call(Allocate, source, map);
        expect(events).toEqual(["read", "read", "allocate", 2, "map", "map"]);
    });

    test("reads typed array inputs through their iterator before mapping", () => {
        const source = new Uint8Array([2, 3]);
        const copy = Uint8Array.from(source, value => {
            source[1] = 6;
            return value;
        });
        expect(copy[1]).toBe(3);
        source[Symbol.iterator] = null;
        expect(Uint8Array.from(source)[1]).toBe(6);
    });

    test("validates receiver and mapper before iteration, then checks the constructed view", () => {
        const source = { get [Symbol.iterator]() { throw new RangeError(); } };
        expect(() => Uint8Array.from.call(() => {}, source)).toThrow(TypeError);
        expect(() => Uint8Array.from(source, null)).toThrow(TypeError);
        expect(() => Uint8Array.from(source)).toThrow(RangeError);
        expect(() => Uint8Array.from.call(Array, [])).toThrow(TypeError);
        function Short() { return new Uint8Array(0); }
        expect(() => Uint8Array.from.call(Short, [1])).toThrow(TypeError);
        expect(() => Uint8Array.from({ length: Infinity })).toThrow(RangeError);
    });
});

describe("Array.fromAsync", () => {
    test("metadata, non-constructor contract, and rejecting on validation errors", async () => {
        const desc = Object.getOwnPropertyDescriptor(Array, "fromAsync");
        expect([desc.writable, desc.enumerable, desc.configurable, desc.value.name, desc.value.length])
            .toEqual([true, false, true, "fromAsync", 1]);
        expect(() => new Array.fromAsync([])).toThrow(TypeError);

        async function expectReject(promise, ErrorType) {
            expect(promise instanceof Promise).toBe(true);
            let caught = null;
            try {
                await promise;
            } catch (error) {
                caught = error;
            }
            expect(caught instanceof ErrorType).toBe(true);
        }

        await expectReject(Array.fromAsync(null), TypeError);
        await expectReject(Array.fromAsync(undefined), TypeError);
        await expectReject(Array.fromAsync([], 123), TypeError);
        await expectReject(Array.fromAsync({ [Symbol.asyncIterator]: 42 }), TypeError);
        await expectReject(Array.fromAsync({ [Symbol.iterator]: 42 }), TypeError);
        await expectReject(Array.fromAsync.call({}, { length: 4294967296 }), RangeError);
    });

    test("handles async iterables, sync iterables, and array-likes with exact await counts and lookup order", async () => {
        const promised = Promise.resolve("kept");
        const asyncSource = {
            [Symbol.asyncIterator]() {
                let i = 0;
                const values = [promised, 2];
                return {
                    async next() {
                        if (i >= values.length) return { value: undefined, done: true };
                        return { value: values[i++], done: false };
                    },
                };
            },
        };
        const fromAsyncIter = await Array.fromAsync(asyncSource);
        expect(fromAsyncIter.length).toBe(2);
        expect(fromAsyncIter[0]).toBe(promised);
        expect(fromAsyncIter[1]).toBe(2);

        let thenableCalls = 0;
        const thenable = {
            then(resolve) {
                thenableCalls += 1;
                resolve(10);
            },
        };
        const mappedSync = await Array.fromAsync(
            [thenable, Promise.resolve(20)],
            async function (value, index) {
                return value + this.offset + index;
            },
            { offset: 5 },
        );
        expect(thenableCalls).toBe(1);
        expect(mappedSync).toEqual([15, 26]);

        const ops = [];
        const arrayLike = {
            get [Symbol.asyncIterator]() { ops.push("asyncIterator"); return undefined; },
            get [Symbol.iterator]() { ops.push("iterator"); return null; },
            get length() { ops.push("length"); return 3; },
            get 0() { ops.push("0"); return Promise.resolve("a"); },
            get 2() { ops.push("2"); return "c"; },
        };
        const fromArrayLike = await Array.fromAsync(arrayLike, (value, index) => `${index}:${value}`);
        expect(ops).toEqual(["asyncIterator", "iterator", "length", "0", "2"]);
        expect(fromArrayLike).toEqual(["0:a", "1:undefined", "2:c"]);

        let mapThenCalls = 0;
        const mappedOnce = await Array.fromAsync([1, 2], value => ({
            then(resolve) {
                mapThenCalls += 1;
                resolve(value * 3);
            },
        }));
        expect(mapThenCalls).toBe(2);
        expect(mappedOnce).toEqual([3, 6]);
    });

    test("supports custom constructors and closes async and sync iterators on abrupt completion", async () => {
        const ctorArgs = [];
        function Box(...args) {
            ctorArgs.push(args);
        }
        const fromIter = await Array.fromAsync.call(Box, [4, 5]);
        const fromLike = await Array.fromAsync.call(Box, { length: 2, 0: 6, 1: 7 });
        expect(fromIter instanceof Box).toBe(true);
        expect([fromIter[0], fromIter[1], fromIter.length]).toEqual([4, 5, 2]);
        expect(fromLike instanceof Box).toBe(true);
        expect([fromLike[0], fromLike[1], fromLike.length]).toEqual([6, 7, 2]);
        expect(ctorArgs).toEqual([[], [2]]);

        const closeLog = [];
        const asyncClosable = {
            [Symbol.asyncIterator]() {
                return {
                    async next() { return { value: 1, done: false }; },
                    async return() {
                        await Promise.resolve();
                        closeLog.push("async-closed");
                        throw new RangeError("ignored close error");
                    },
                };
            },
        };
        let caughtAsync = null;
        try {
            await Array.fromAsync(asyncClosable, async () => {
                throw new Error("original-async");
            });
        } catch (error) {
            caughtAsync = error;
        }
        expect(closeLog).toEqual(["async-closed"]);
        expect(caughtAsync.message).toBe("original-async");

        let syncClosed = 0;
        function* yieldingReject() {
            try {
                yield { then(_, reject) { reject(new Error("thenable-reject")); } };
            } finally {
                syncClosed += 1;
            }
        }
        let caughtSync = null;
        try {
            await Array.fromAsync(yieldingReject());
        } catch (error) {
            caughtSync = error;
        }
        expect(syncClosed).toBe(1);
        expect(caughtSync.message).toBe("thenable-reject");

        let defineClosed = 0;
        const frozenTarget = function () { return Object.freeze({}); };
        const syncForFreeze = {
            [Symbol.iterator]() {
                return {
                    next() { return { value: 1, done: false }; },
                    return() { defineClosed += 1; return { done: true }; },
                };
            },
        };
        let caughtDefine = null;
        try {
            await Array.fromAsync.call(frozenTarget, syncForFreeze);
        } catch (error) {
            caughtDefine = error;
        }
        expect(defineClosed).toBe(1);
        expect(caughtDefine instanceof TypeError).toBe(true);

        const ctorCloseLog = [];
        function ThrowingCtor() {
            ctorCloseLog.push("ctor");
            throw new Error("ctor-failed");
        }
        const asyncForCtor = {
            [Symbol.asyncIterator]() {
                return {
                    async next() {
                        ctorCloseLog.push("unexpected-next");
                        return { value: 1, done: false };
                    },
                    async return() {
                        await Promise.resolve();
                        ctorCloseLog.push("async-return");
                        throw new RangeError("ignored-return-error");
                    },
                };
            },
        };
        let caughtAsyncCtor = null;
        try {
            await Array.fromAsync.call(ThrowingCtor, asyncForCtor);
        } catch (error) {
            caughtAsyncCtor = error;
        }
        expect(ctorCloseLog).toEqual(["ctor", "async-return"]);
        expect(caughtAsyncCtor.message).toBe("ctor-failed");

        let syncCtorClosed = 0;
        const syncForCtor = {
            [Symbol.iterator]() {
                return {
                    next() { return { value: 1, done: false }; },
                    return() {
                        syncCtorClosed += 1;
                        return { done: true };
                    },
                };
            },
        };
        let caughtSyncCtor = null;
        try {
            await Array.fromAsync.call(ThrowingCtor, syncForCtor);
        } catch (error) {
            caughtSyncCtor = error;
        }
        expect(syncCtorClosed).toBe(1);
        expect(caughtSyncCtor.message).toBe("ctor-failed");
    });

    test("Array.from observes mid-loop mutations on array-like sources and prototypes", () => {
        const source = { length: 4 };
        const fromMutated = Array.from(source, (value, index) => {
            if (index === 0) source[2] = "added";
            return `${index}:${value}`;
        });
        expect(fromMutated).toEqual(["0:undefined", "1:undefined", "2:added", "3:undefined"]);

        const protoSource = { length: 3 };
        const fromProtoShift = Array.from(protoSource, (value, index) => {
            if (index === 0) Object.setPrototypeOf(protoSource, { 2: "inherited" });
            return `${index}:${value}`;
        });
        expect(fromProtoShift).toEqual(["0:undefined", "1:undefined", "2:inherited"]);

        const strictThis = Array.from({ length: 2 }, function (_, index) {
            "use strict";
            return this + index;
        }, 10);
        expect(strictThis).toEqual([10, 11]);
    });

    test("array callback methods handle mutation, scoped returns, rest params, and shared flatMap arrays", () => {
        const shared = [10, 20];
        const flattened = [1, 2, 3].flatMap(x => (x === 2 ? shared : [x, x + 1]));
        expect(flattened).toEqual([1, 2, 10, 20, 3, 4]);
        expect(shared).toEqual([10, 20]);

        const selfRef = [];
        selfRef.push(selfRef);
        const flatSelf = [0].flatMap(() => selfRef);
        expect(flatSelf.length).toBe(1);
        expect(flatSelf[0]).toBe(selfRef);

        // Callback returning from inside a block scope exercises the slow leave/pop path.
        const scoped = [1, 2, 3, 4].map(x => {
            {
                let doubled = x * 2;
                const offset = () => doubled;
                if (x > 0) return offset() + 1;
            }
            return 0;
        });
        expect(scoped).toEqual([3, 5, 7, 9]);

        // Rest-parameter callback exercises non-plain bytecode callback session path.
        const restMapped = [5, 6].map((...args) => args[0] + args[1] + args[2].length);
        expect(restMapped).toEqual([7, 9]);

        // Filter preserves the element read before the callback mutates the source array.
        const mutable = [10, 20, 30, 40];
        const kept = mutable.filter((value, index, arr) => {
            if (index === 0) arr[0] = 999;
            if (index === 1) delete arr[2];
            return value >= 10;
        });
        expect(kept).toEqual([10, 20, 40]);

        // Reduce with zero-parameter callback and object initial value.
        const initObj = { count: 1 };
        expect([1, 2].reduce(() => 7, initObj)).toBe(7);
        expect([1, 2, 3].reduceRight((acc, x) => acc + x, "")).toBe("321");

        // Direct push/pop preserve non-writable length and frozen array errors.
        const list = [1, 2];
        expect(list.push(3, 4)).toBe(4);
        expect(list.pop()).toBe(4);
        expect(list.push()).toBe(3);
        expect(list).toEqual([1, 2, 3]);
        expect(() => Object.freeze([1]).push(2)).toThrow(TypeError);
        expect(() => Object.freeze([1]).pop()).toThrow(TypeError);
        expect([].pop()).toBe(undefined);
    });
});
