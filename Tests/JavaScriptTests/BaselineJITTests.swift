import Synchronization
import Testing

@testable import JavaScript

@Suite("Baseline JIT")
struct BaselineJITTests {
    /// Evaluates `source` under `.off`, `.auto`, and `.force` and verifies all three produce identical results.
    private func expectDifferential(
        _ source: String,
        limits: JSExecutionLimits = JSExecutionLimits()
    ) throws -> JSValue {
        var offLimits = limits
        offLimits.jitMode = .off
        var autoLimits = limits
        autoLimits.jitMode = .auto
        var forceLimits = limits
        forceLimits.jitMode = .force

        let offCtx = JSContext(limits: offLimits)
        defer { offCtx.invalidate() }
        let autoCtx = JSContext(limits: autoLimits)
        defer { autoCtx.invalidate() }
        let forceCtx = JSContext(limits: forceLimits)
        defer { forceCtx.invalidate() }

        let offVal = try offCtx.evaluate(source)
        let autoVal = try autoCtx.evaluate(source)
        let forceVal = try forceCtx.evaluate(source)

        #expect(offCtx.interpreter.jitCodePool == nil, "jitMode=.off must allocate zero MAP_JIT slabs")
        #expect(sameJSValue(offVal, autoVal), "auto diverged from off: off=\(offVal) auto=\(autoVal)")
        #expect(sameJSValue(offVal, forceVal), "force diverged from off: off=\(offVal) force=\(forceVal)")
        return forceVal
    }

    private func sameJSValue(_ lhs: JSValue, _ rhs: JSValue) -> Bool {
        switch (lhs, rhs) {
        case (.undefined, .undefined), (.null, .null):
            return true
        case (.boolean(let a), .boolean(let b)):
            return a == b
        case (.number(let a), .number(let b)):
            if a.isNaN && b.isNaN { return true }
            return a.bitPattern == b.bitPattern
        case (.string(let a), .string(let b)):
            return a == b
        default:
            return lhs.description == rhs.description
        }
    }

    @Test("Arithmetic, unary, inc/dec, and truthiness match interpreter")
    func arithmeticAndUnary() throws {
        let source = """
            function compute(a, b) {
                let x = a + b;
                let y = x - 3.5;
                let z = y * 2.25;
                let w = z / 1.5;
                let n = -w;
                let p = +n;
                let r = (a % b) + (17 % 5) + ((-7) % 3) + (5.5 % 2);
                let c = 10;
                let c1 = ++c;
                let c2 = --c;
                let c3 = c++;
                let c4 = c--;
                // Self-assignment post-increment must keep old value.
                let s = 42;
                s = s++;
                let s2 = 42;
                s2 = s2--;
                let pows = [
                    a ** 0, a ** -0, a ** 1, a ** 2, a ** 3,
                    NaN ** 0, NaN ** 1, NaN ** 2,
                    (-0) ** 1, (-0) ** 2, (-Infinity) ** 2, Infinity ** 0,
                ].map(v => Object.is(v, -0) ? "-0" : String(v)).join(",");
                let nots = [
                    !0, !-0, !NaN, !1, !-1, !Infinity,
                    !true, !false, !null, !undefined, !"", !"hi", !{}
                ].map(v => v ? 1 : 0).join(",");
                return [x, y, z, w, n, p, r, c, c1, c2, c3, c4, s, s2, pows, nots].join("|");
            }
            let out = "";
            for (let i = 0; i < 80; i++) {
                out = compute(i + 1, (i % 7) + 1);
            }
            out;
            """
        _ = try expectDifferential(source)
    }

    @Test("NaN, Infinity, -0, and all relational/equality branch edge cases")
    func nanInfinitySignedZeroAndBranches() throws {
        let source = """
            function testRel(a, b) {
                let r = 0;
                if (a < b) r |= 1;
                if (!(a < b)) r |= 2;
                if (a <= b) r |= 4;
                if (!(a <= b)) r |= 8;
                if (a > b) r |= 16;
                if (!(a > b)) r |= 32;
                if (a >= b) r |= 64;
                if (!(a >= b)) r |= 128;
                if (a === b) r |= 256;
                if (a !== b) r |= 512;
                // Also materialize boolean comparisons (non-branch opcodes).
                let b1 = (a < b) ? 1 : 0;
                let b2 = (a <= b) ? 2 : 0;
                let b3 = (a > b) ? 4 : 0;
                let b4 = (a >= b) ? 8 : 0;
                let b5 = (a === b) ? 16 : 0;
                let b6 = (a !== b) ? 32 : 0;
                return r + ":" + (b1 | b2 | b3 | b4 | b5 | b6);
            }
            function testConstBranches(a) {
                let r = 0;
                if (a < 0) r |= 1;
                if (!(a < 0)) r |= 2;
                if (a <= 0) r |= 4;
                if (!(a <= 0)) r |= 8;
                if (a > 0) r |= 16;
                if (!(a > 0)) r |= 32;
                if (a >= 0) r |= 64;
                if (!(a >= 0)) r |= 128;
                if (a === 0) r |= 256;
                if (a !== 0) r |= 512;
                return r;
            }
            function testNullishAndDefault(x = 99) {
                let a = x ?? -1;
                let b = (x === null || x === undefined) ? "nullish" : "present";
                return a + "/" + b;
            }
            const vals = [NaN, -Infinity, -1, -0, 0, 1, Infinity, "2", "10", null, undefined];
            let results = [];
            for (let i = 0; i < vals.length; i++) {
                results.push(testConstBranches(vals[i]));
                for (let j = 0; j < vals.length; j++) {
                    results.push(testRel(vals[i], vals[j]));
                }
            }
            results.push(Object.is(-0, -0));
            results.push(Object.is(-0, -1 * 0));
            results.push(Object.is(0, -(-0)));
            results.push(testNullishAndDefault(undefined));
            results.push(testNullishAndDefault(null));
            results.push(testNullishAndDefault(0));
            results.push(testNullishAndDefault(""));
            results.join(";");
            """
        _ = try expectDifferential(source)
    }

    @Test("Bitwise and shift edge cases match interpreter")
    func bitwiseAndShifts() throws {
        let source = """
            function bitOps(a, b) {
                return [
                    a & b, a | b, a ^ b, a << b, a >> b, a >>> b, ~a,
                    a & 0xff, a | 0x100, a ^ 0x55aa, a << 3, a >> 2, a >>> 1, a >>> 0,
                    a & 0xffffffff, a | 0
                ].join(",");
            }
            const cases = [
                [0, 0], [-0, 0], [-1, 0], [-1, 1], [-1, 31], [-1, 32], [-1, -1],
                [0x7fffffff, 1], [-0x80000000, 1], [-0x80000000, 0],
                [2147483648, 0], [4294967295, 0], [4294967296, 1],
                [1.9, 2.7], [-1.9, 1.5], [NaN, 3], [Infinity, 1], [-Infinity, 2],
                [1e20, 5], ["12", "3"]
            ];
            let out = [];
            for (let iter = 0; iter < 5; iter++) {
                for (let i = 0; i < cases.length; i++) {
                    out.push(bitOps(cases[i][0], cases[i][1]));
                }
            }
            out.join("|");
            """
        let result = try expectDifferential(source)
        #expect(result.description.contains("4294967295"))
    }

    @Test("OSR tier-up in hot loop and call-count tier-up set jitEntry, while .off stays nil")
    func tierUpAndOffAllocation() throws {
        // 1. Hot function call-count tier-up under .auto
        let autoCtx = JSContext(limits: JSExecutionLimits(jitMode: .auto))
        defer { autoCtx.invalidate() }
        guard
            case .object(let fn) = try autoCtx.evaluate(
                """
                function addOne(x) { return x + 1; }
                addOne;
                """
            )
        else {
            Issue.record("expected function")
            return
        }
        // Cold calls (< 256): should not compile or allocate MAP_JIT slabs yet.
        _ = try autoCtx.evaluate("addOne(1); addOne(2); addOne(3);")
        let code = try #require(fn.scriptFunction?.node.takeUnretainedValue().compiled)
        #expect(code.jitEntry == nil, "cold function under 256 calls must not compile in .auto")
        #expect(autoCtx.interpreter.jitCodePool == nil)

        // Warm past 256 calls: should compile and populate jitEntry + jitOffsets.
        let sum = try autoCtx.evaluate(
            """
            let s = 0;
            for (let i = 0; i < 350; i++) s += addOne(i);
            s;
            """
        )
        #expect(sameJSValue(sum, .number(61425)))
        #expect(code.jitEntry != nil)
        #expect(code.jitOffsets != nil)
        #expect(autoCtx.interpreter.jitCodePool != nil)

        // 2. Single-call OSR loop tier-up under .baseline (Tier-1) and .auto (promotes to Tier-2)
        let baselineOsrCtx = JSContext(limits: JSExecutionLimits(jitMode: .baseline))
        defer { baselineOsrCtx.invalidate() }
        guard
            case .object(let baselineLoopFn) = try baselineOsrCtx.evaluate(
                """
                function hotLoopBaseline(n) {
                    let s = 0;
                    for (let i = 0; i < n; i++) s += i;
                    return s;
                }
                hotLoopBaseline;
                """
            )
        else {
            Issue.record("expected function")
            return
        }
        let baselineOsrResult = try baselineOsrCtx.evaluate("hotLoopBaseline(2000);")
        #expect(sameJSValue(baselineOsrResult, .number(1_999_000)))
        let baselineLoopCode = try #require(
            baselineLoopFn.scriptFunction?.node.takeUnretainedValue().compiled
        )
        #expect(baselineLoopCode.jitEntry != nil, "single call with hot loop must OSR-compile in .baseline")
        #expect(baselineLoopCode.jitTier2Entry == nil, ".baseline must not promote to Tier-2")

        let osrCtx = JSContext(limits: JSExecutionLimits(jitMode: .auto))
        defer { osrCtx.invalidate() }
        guard
            case .object(let loopFn) = try osrCtx.evaluate(
                """
                function hotLoop(n) {
                    let s = 0;
                    for (let i = 0; i < n; i++) s += i;
                    return s;
                }
                hotLoop;
                """
            )
        else {
            Issue.record("expected function")
            return
        }
        let osrResult = try osrCtx.evaluate("hotLoop(2000);")
        #expect(sameJSValue(osrResult, .number(1_999_000)))
        let loopCode = try #require(loopFn.scriptFunction?.node.takeUnretainedValue().compiled)
        #expect(
            loopCode.jitEntry != nil || loopCode.jitTier2Entry != nil,
            "single call with hot loop must OSR-compile in .auto"
        )
        #expect(loopCode.jitTier2Entry != nil, "hot loop in .auto must promote to Tier-2")

        // 3. .off must never compile or allocate MAP_JIT slabs.
        let offCtx = JSContext(limits: JSExecutionLimits(jitMode: .off))
        defer { offCtx.invalidate() }
        guard
            case .object(let offFn) = try offCtx.evaluate(
                """
                function offLoop(n) {
                    let s = 0;
                    for (let i = 0; i < n; i++) s += i;
                    return s;
                }
                let r = 0;
                for (let k = 0; k < 100; k++) r += offLoop(50);
                offLoop;
                """
            )
        else {
            Issue.record("expected function")
            return
        }
        let offCode = try #require(offFn.scriptFunction?.node.takeUnretainedValue().compiled)
        #expect(offCode.jitEntry == nil)
        #expect(offCode.jitOffsets == nil)
        #expect(offCtx.interpreter.jitCodePool == nil)
    }

    @Test("Step limits and interruption checks trigger cleanly inside JIT loops")
    func stepLimitsAndInterruption() throws {
        var limits = JSExecutionLimits(maximumSteps: 500)
        limits.jitMode = .force
        let ctx = JSContext(limits: limits)
        defer { ctx.invalidate() }
        #expect(throws: JSError.self) {
            _ = try ctx.evaluate("let i = 0; while (true) { i++; }")
        }

        // Interruption check inside a JIT loop.
        var intLimits = JSExecutionLimits(maximumSteps: 10_000_000)
        intLimits.jitMode = .force
        let intCtx = JSContext(limits: intLimits)
        defer { intCtx.invalidate() }
        let polls = Atomic<Int>(0)
        intCtx.setInterruptionCheck {
            polls.wrappingAdd(1, ordering: .relaxed).newValue >= 3
        }
        #expect(throws: JSError.self) {
            _ = try intCtx.evaluate("let s = 0; for (let i = 0; i < 1000000; i++) s += i; s;")
        }
        #expect(polls.load(ordering: .relaxed) >= 3)
    }

    @Test("Exceptions inside JIT caught in same frame, caller frame, and uncaught")
    func exceptionsInJIT() throws {
        let source = """
            function innerThrow(x) {
                if (x > 10) throw new Error("boom:" + x);
                return x * 2;
            }
            function sameFrameCatch(x) {
                let acc = 0;
                try {
                    for (let i = 0; i < x; i++) {
                        if (i === 5) throw i * 10;
                        acc += i;
                    }
                } catch (e) {
                    acc += e;
                } finally {
                    acc += 1000;
                }
                return acc;
            }
            function callerCatch(x) {
                try {
                    return innerThrow(x);
                } catch (e) {
                    return e.message;
                }
            }
            [sameFrameCatch(20), callerCatch(5), callerCatch(15)].join("|");
            """
        let val = try expectDifferential(source)
        #expect(sameJSValue(val, .string("1060|10|boom:15")))

        // Uncaught exception propagates out of JIT cleanly.
        let forceCtx = JSContext(limits: JSExecutionLimits(jitMode: .force))
        defer { forceCtx.invalidate() }
        #expect(throws: JSError.self) {
            _ = try forceCtx.evaluate("function fail() { throw new TypeError('bad'); } fail();")
        }
    }

    @Test("Deep recursion keeps O(1) native stack depth in executeJITLoop")
    func deepRecursion() throws {
        let source = """
            function sumDown(n) {
                if (n <= 0) return 0;
                return n + sumDown(n - 1);
            }
            function even(n) { return n === 0 ? true : odd(n - 1); }
            function odd(n) { return n === 0 ? false : even(n - 1); }
            sumDown(2000) + ":" + even(500) + ":" + odd(500);
            """
        let val = try expectDifferential(source)
        #expect(sameJSValue(val, .string("2001000:true:false")))
    }

    @Test("getNamed and setNamed IC hits, shape transitions, plain/object transitions, and prototypes")
    func propertyInlineCaches() throws {
        let source = """
            function sumPoint(p) {
                return p.x + p.y;
            }
            function movePoint(p, dx, dy) {
                p.x = p.x + dx;
                p.y = p.y + dy;
                return p.x + p.y;
            }
            const p1 = { x: 1, y: 2 };
            const p2 = { x: 10, y: 20 };
            let total = 0;
            for (let i = 0; i < 100; i++) {
                total += sumPoint(p1) + sumPoint(p2);
                movePoint(p1, 1, 2);
            }
            // Shape transition (different property order & added property).
            const p3 = { y: 5, x: 7, z: 9 };
            total += sumPoint(p3);
            total += movePoint(p3, 3, 4);

            // Overwriting plain property with object and back to plain (refcount safety).
            const box = { v: 1 };
            function setV(o, val) { o.v = val; return o.v; }
            let checks = [];
            for (let i = 0; i < 80; i++) {
                setV(box, i);
            }
            const objA = { tag: "A" };
            const objB = { tag: "B" };
            checks.push(setV(box, objA).tag);
            checks.push(setV(box, objA).tag); // same object
            checks.push(setV(box, objB).tag); // different object
            checks.push(setV(box, "str"));    // string
            checks.push(setV(box, 123));      // back to plain number

            // Getter / setter and prototype lookup.
            let backing = 10;
            const proto = { inherited: 42 };
            const child = Object.create(proto);
            Object.defineProperty(child, "prop", {
                get() { return backing; },
                set(v) { backing = v * 2; }
            });
            function readProp(o) { return o.prop + o.inherited + (o.missing ?? 0); }
            function writeProp(o, v) { o.prop = v; }
            for (let i = 0; i < 80; i++) {
                writeProp(child, i);
                total += readProp(child);
            }
            total + "|" + checks.join(",");
            """
        _ = try expectDifferential(source)
    }

    @Test("Closures, generators, async functions, and switch statements match interpreter")
    func closuresGeneratorsAsyncAndSwitch() throws {
        let source = """
            function makeCounter(start) {
                let n = start;
                return function(step) {
                    n += step;
                    return n;
                };
            }
            const inc = makeCounter(10);
            let cSum = 0;
            for (let i = 1; i <= 80; i++) cSum += inc(i);

            function* fib(limit) {
                let a = 0, b = 1;
                for (let i = 0; i < limit; i++) {
                    yield a;
                    let t = a + b;
                    a = b;
                    b = t;
                }
            }
            let gSum = 0;
            for (const v of fib(15)) gSum += v;

            function classify(x) {
                switch (x) {
                case 0: return 10;
                case 1: return 20;
                case 2: return 30;
                default: return x * 2;
                }
            }
            let sSum = 0;
            for (let i = 0; i < 80; i++) sSum += classify(i % 5);

            let asyncOut = 0;
            async function computeAsync(n) {
                let s = 0;
                for (let i = 1; i <= n; i++) {
                    s += await Promise.resolve(i);
                }
                return s;
            }
            computeAsync(10).then(v => { asyncOut = v; });

            cSum + "|" + gSum + "|" + sSum;
            """
        _ = try expectDifferential(source)

        // Verify async resolution produces identical result after microtask checkpoint.
        let offCtx = JSContext(limits: JSExecutionLimits(jitMode: .off))
        defer { offCtx.invalidate() }
        let forceCtx = JSContext(limits: JSExecutionLimits(jitMode: .force))
        defer { forceCtx.invalidate() }
        let asyncScript = """
            var res = 0;
            async function f(n) {
                let acc = 0;
                for (let i = 1; i <= n; i++) acc += await Promise.resolve(i * 2);
                return acc;
            }
            f(20).then(v => { res = v; });
            """
        _ = try offCtx.evaluate(asyncScript)
        try offCtx.performMicrotaskCheckpoint()
        _ = try forceCtx.evaluate(asyncScript)
        try forceCtx.performMicrotaskCheckpoint()
        let offRes = try offCtx.evaluate("res")
        let forceRes = try forceCtx.evaluate("res")
        #expect(sameJSValue(offRes, .number(420)))
        #expect(sameJSValue(forceRes, .number(420)))
    }

    @Test("Reused JSProgramNode keeps its JIT code pool alive across interpreter lifetimes")
    func reusedProgramKeepsJITPoolAlive() throws {
        let program: JSProgramNode
        do {
            let first = JSContext(limits: JSExecutionLimits(jitMode: .force))
            defer { first.invalidate() }
            program = try first.interpreter.parse(
                """
                function sum(n) {
                    let s = 0;
                    for (let i = 1; i <= n; i++) s += i;
                    return s;
                }
                sum(100);
                """
            )
            let r1 = try first.interpreter.run(program)
            #expect(sameJSValue(r1, .number(5050)))
        }
        // First context and its JSInterpreter have been deallocated; reusing `program` must still work.
        let second = JSContext(limits: JSExecutionLimits(jitMode: .force))
        defer { second.invalidate() }
        let r2 = try second.interpreter.run(program)
        #expect(sameJSValue(r2, .number(5050)))
    }

    @Test("Dense getElement, setElement, and getLength cover vacant prefix, bounds, frozen, typed, and proxy")
    func denseArraysAndElementGuards() throws {
        let source = """
            function sumAndMutate(arr) {
                let s = 0;
                const n = arr.length;
                for (let i = 0; i < n; i++) {
                    s += arr[i];
                    arr[i] = arr[i] + 1;
                }
                return s + ":" + arr.length;
            }
            // Vacant prefix after shift()
            const q = [10, 20, 30, 40, 50, 60];
            q.shift();
            q.shift();
            const r1 = sumAndMutate(q);
            const r2 = sumAndMutate(q);

            // Object elements and overwriting array register with its own length
            const objs = [{ v: 1 }, { v: 2 }, { v: 3 }, { v: 4 }];
            function readObjElements(list) {
                let acc = 0;
                for (let i = 0; i < list.length; i++) {
                    const p = list[i];
                    acc += p.v;
                }
                let x = list;
                x = x.length;
                return acc + x;
            }
            let rObj = 0;
            for (let i = 0; i < 80; i++) rObj = readObjElements(objs);

            // Store objects into a previously plain-number array (triggers holdsObjects registration)
            function writeBox(a, idx, v) { a[idx] = v; return a[idx]; }
            const mixed = [1, 2, 3];
            const b1 = { k: 7 }, b2 = { k: 9 };
            for (let i = 0; i < 70; i++) writeBox(mixed, 0, i);
            const rBox = writeBox(mixed, 1, b1).k + writeBox(mixed, 1, b2).k + writeBox(mixed, 1, 5);

            // Edge indices: -0, negative, float, out-of-bounds, NaN, Infinity, string
            function edgeRead(a, k) { return a[k]; }
            const edgeArr = [11, 22, 33];
            const edgeResults = [
                edgeRead(edgeArr, -0),
                edgeRead(edgeArr, -1),
                edgeRead(edgeArr, 1.5),
                edgeRead(edgeArr, 3),
                edgeRead(edgeArr, 100),
                edgeRead(edgeArr, NaN),
                edgeRead(edgeArr, Infinity),
                edgeRead(edgeArr, "1"),
            ].map(v => String(v)).join(",");

            // Frozen array: reads succeed, strict writes throw, sloppy writes fail silently
            const frozen = Object.freeze([5, 6, 7]);
            function readFrozen(a, i) { return a[i] + a.length; }
            function writeFrozenSloppy(a, i, v) { a[i] = v; return a[i]; }
            function writeFrozenStrict(a, i, v) {
                "use strict";
                try { a[i] = v; return "ok"; } catch (e) { return e.name; }
            }
            let rFrozen = 0;
            for (let i = 0; i < 70; i++) rFrozen += readFrozen(frozen, i % 3);
            const rFrozenW = writeFrozenSloppy(frozen, 1, 99) + ":" + writeFrozenStrict(frozen, 1, 99);

            // Non-writable element via defineProperty
            const partial = [1, 2, 3];
            Object.defineProperty(partial, 1, { writable: false });
            const rPartial = writeFrozenSloppy(partial, 1, 88) + ":" + writeFrozenStrict(partial, 1, 88);

            // TypedArray, plain object, string, and Proxy
            const ta = new Int32Array([4, 5, 6]);
            function sumAny(x) {
                let s = 0;
                for (let i = 0; i < x.length; i++) s += x[i];
                return s;
            }
            let proxyReads = 0, proxyWrites = 0;
            const px = new Proxy([1, 2, 3], {
                get(t, p, r) { if (p === "0" || p === "1" || p === "2") proxyReads++; return Reflect.get(t, p, r); },
                set(t, p, v, r) { proxyWrites++; return Reflect.set(t, p, v, r); }
            });
            const rTa = sumAny(ta);
            const rPx = sumAndMutate(px) + ":" + proxyReads + ":" + proxyWrites;
            const plainObj = { length: 2, 0: 10, 1: 20 };
            const rPlain = sumAny(plainObj);

            [r1, r2, rObj, rBox, edgeResults, rFrozen, rFrozenW, rPartial, rTa, rPx, rPlain].join("|");
            """
        _ = try expectDifferential(source)
    }

    @Test("getVariable, setVariable, and getCallVariable cover local, closure, global, const, TDZ, and with")
    func variableCachesAndErrors() throws {
        let source = """
            var globalCounter = 10;
            function bumpGlobal(n) {
                globalCounter = globalCounter + n;
                return globalCounter;
            }
            function makeNested(seed) {
                let a = seed;
                return function mid(step) {
                    let b = step * 2;
                    return function inner(k) {
                        a = a + k;
                        b = b + k;
                        return a + b + bumpGlobal(1);
                    };
                };
            }
            const fn = makeNested(5)(3);
            let sum = 0;
            for (let i = 0; i < 80; i++) sum += fn(1);

            // Const assignment error must throw TypeError even in hot function
            function testConst() {
                const c = 42;
                try {
                    c = 99;
                    return "no-throw";
                } catch (e) {
                    return e.name + ":" + c;
                }
            }
            let rConst = "";
            for (let i = 0; i < 70; i++) rConst = testConst();

            // TDZ error on read and write before initialization
            function testTDZRead(flag) {
                try {
                    if (flag) return x;
                    let x = 1;
                    return x;
                } catch (e) {
                    return e.name;
                }
            }
            function testTDZWrite(flag) {
                try {
                    if (flag) { y = 2; }
                    let y = 1;
                    return y;
                } catch (e) {
                    return e.name;
                }
            }
            let rTDZ = testTDZRead(false) + "," + testTDZRead(true) + "," + testTDZWrite(false) + "," + testTDZWrite(true);

            // Dynamic `with` scope fallback for getVariable / getCallVariable
            function testWith(obj) {
                let total = 0;
                with (obj) {
                    for (let i = 0; i < 10; i++) {
                        total += getVal();
                    }
                }
                return total;
            }
            const rWith = testWith({ base: 7, getVal() { return this.base; } });

            [sum, globalCounter, rConst, rTDZ, rWith].join("|");
            """
        _ = try expectDifferential(source)
    }

    @Test("Remainder edge cases match interpreter for variable and constant divisors")
    func remainderEdgeCases() throws {
        let source = """
            function remVar(a, b) { return a % b; }
            function remConst3(a) { return a % 3; }
            function remConstNeg(a) { return a % -3; }
            function remConstZero(a) { return a % 0; }
            const pairs = [
                [-5, 3], [5, -3], [-5, -3], [0, 3], [-0, 3], [5, 0], [-5, 0],
                [NaN, 3], [3, NaN], [Infinity, 3], [3, Infinity], [-Infinity, 3],
                [3e9, 7], [1e16, 3], [5.5, 2], [5, 1.5], [17, 5], [2147483647, 13]
            ];
            let out = [];
            for (let iter = 0; iter < 5; iter++) {
                for (let i = 0; i < pairs.length; i++) {
                    const a = pairs[i][0], b = pairs[i][1];
                    const v = remVar(a, b);
                    out.push(Object.is(v, -0) ? "-0" : String(v));
                }
                out.push(Object.is(remConst3(-0), -0) ? "-0" : String(remConst3(-0)));
                out.push(String(remConst3(-5)));
                out.push(String(remConst3(3e9)));
                out.push(String(remConstNeg(5)));
                out.push(String(remConstZero(5)));
            }
            out.join(",");
            """
        _ = try expectDifferential(source)
    }

    @Test("switchInteger covers dense ranges, negative min, fallthrough, -0, floats, and non-numbers")
    func switchIntegerEdgeCases() throws {
        let source = """
            function swNeg(x) {
                switch (x) {
                case -2: return "m2";
                case -1: return "m1";
                case 0: return "z";
                case 1:
                case 2: return "1or2";
                case 3: return "3";
                default: return "def";
                }
            }
            const inputs = [-3, -2, -1, -0, 0, 1, 2, 3, 4, 1.5, NaN, Infinity, -Infinity, 2147483648, "0", "1", null, undefined, {}];
            let out = [];
            for (let iter = 0; iter < 5; iter++) {
                for (let i = 0; i < inputs.length; i++) {
                    out.push(swNeg(inputs[i]));
                }
            }
            out.join(",");
            """
        _ = try expectDifferential(source)
    }

    @Test("callNamed direct builtins cover Math.*, Array.prototype.push, non-plain dst, and slow fallbacks")
    func callNamedDirectBuiltins() throws {
        let source = """
            function mathLoop(n) {
                let x = 0.5, y = 1.5;
                for (let i = 1; i <= n; i++) {
                    x = x * 1.0001 + y / i - 0.25;
                    y = Math.sqrt(x * x + y) + Math.abs(x) * 0.125;
                    if (y > 50) y -= 50;
                }
                // Overwrite non-plain destination register with Math.sqrt result
                let slot = { tag: "obj" };
                slot = Math.sqrt(16);
                // Non-number fallback to general builtin
                const coerced = Math.sqrt("25") + Math.abs("-7") + Math.round("3.6");
                return Math.round(x * 1000) + Math.round(y * 1000) + slot + coerced;
            }
            function pushLoop(n) {
                const a = [];
                for (let i = 0; i < n; i++) a.push(i);
                return a.length + a[0] + a[n - 1];
            }
            mathLoop(400) + "|" + pushLoop(200);
            """
        _ = try expectDifferential(source)
    }

    @Test("Deep JIT-to-JIT recursion, mixed JIT-interpreter calls, and multi-frame exception unwinding")
    func jitToJitCallsMixedAndUnwinding() throws {
        let source = """
            // 1. Deep JIT-to-JIT recursion (depth >= 2500, proving O(1) native stack)
            function sumDeep(n) {
                if (n <= 0) return 0;
                return n + sumDeep(n - 1);
            }
            function ping(n) { return n === 0 ? 1 : pong(n - 1); }
            function pong(n) { return n === 0 ? 0 : ping(n - 1); }

            // 2. Mixed JIT <-> interpreter calls (eval/arguments/rest prevent plain entry)
            function interpArgs() {
                let s = 0;
                for (let i = 0; i < arguments.length; i++) s += arguments[i];
                return s;
            }
            function jitCallsInterp(n) {
                let s = 0;
                for (let i = 0; i < n; i++) s += interpArgs(i, 1, 2);
                return s;
            }
            function hotInner(x) { return x * 3 + 1; }
            function interpCallsJit(n) {
                let dummy = eval("1");
                let s = 0;
                for (let i = 0; i < n; i++) s += hotInner(i);
                return s + dummy;
            }

            // 3. Multi-frame JIT-to-JIT exception unwinding with finally & strictness restoration
            let trace = [];
            function f5(x) {
                "use strict";
                if (x === 0) throw new RangeError("deep-boom");
                return x;
            }
            function f4(x) { try { return f5(x); } finally { trace.push("f4"); } }
            function f3(x) { return f4(x) + 1; }
            function f2(x) { try { return f3(x); } finally { trace.push("f2"); } }
            function f1(x) {
                try {
                    return f2(x);
                } catch (e) {
                    return e.name + ":" + e.message + ":" + trace.join(",");
                }
            }
            // Warm all frames first so they are JIT-compiled before throwing
            let warm = 0;
            for (let i = 1; i <= 70; i++) {
                trace = [];
                warm += f1(i);
            }
            trace = [];
            const unwound = f1(0);

            [sumDeep(2500), ping(1000), jitCallsInterp(100), interpCallsJit(100), warm, unwound].join("|");
            """
        let result = try expectDifferential(source)
        #expect(result.description.contains("3126250"))
        #expect(result.description.contains("RangeError:deep-boom:f4,f2"))

        // Uncaught exception unwinding across multiple JIT-to-JIT frames
        let forceCtx = JSContext(limits: JSExecutionLimits(jitMode: .force))
        defer { forceCtx.invalidate() }
        #expect(throws: JSError.self) {
            _ = try forceCtx.evaluate(
                """
                function a(n) { return n <= 0 ? (function(){ throw new Error("top"); })() : b(n - 1); }
                function b(n) { return a(n); }
                a(20);
                """
            )
        }
    }

    @Test("Static eligibility skips fallback-dominated functions in .auto while .force still compiles")
    func staticEligibilityAutoVsForce() throws {
        // `swapPrivate` has 6 private-field ops (fallback-only) vs 2 native ops => < 60% weighted coverage.
        let source = """
            class Box {
                #a = 1;
                #b = 2;
                #c = 3;
                swapPrivate() {
                    const t = this.#a;
                    this.#a = this.#b;
                    this.#b = this.#c;
                    this.#c = t;
                    return this.#a;
                }
            }
            const b = new Box();
            let sum = 0;
            for (let i = 0; i < 360; i++) {
                sum += b.swapPrivate();
            }
            ({ fn: Box.prototype.swapPrivate, sum });
            """

        // Under .auto, `swapPrivate` must be skipped (jitAttempted == true, jitEntry == nil).
        let autoCtx = JSContext(limits: JSExecutionLimits(jitMode: .auto))
        defer { autoCtx.invalidate() }
        let autoRes = try autoCtx.evaluate(source)
        let autoSum = try autoCtx.property("sum", of: autoRes)
        #expect(sameJSValue(autoSum, .number(720)))
        guard case .object(let autoFn) = try autoCtx.property("fn", of: autoRes) else {
            Issue.record("expected function")
            return
        }
        let autoCode = try #require(autoFn.scriptFunction?.node.takeUnretainedValue().compiled)
        #expect(autoCode.jitAttempted == true)
        #expect(autoCode.jitEntry == nil)
        #expect(autoCtx.interpreter.jitTelemetry.skippedFunctions >= 1)

        // Under .force, `swapPrivate` must still compile (100% compilation coverage for Test262).
        let forceCtx = JSContext(limits: JSExecutionLimits(jitMode: .force))
        defer { forceCtx.invalidate() }
        let forceRes = try forceCtx.evaluate(source)
        let forceSum = try forceCtx.property("sum", of: forceRes)
        #expect(sameJSValue(forceSum, .number(720)))
        guard case .object(let forceFn) = try forceCtx.property("fn", of: forceRes) else {
            Issue.record("expected function")
            return
        }
        let forceCode = try #require(forceFn.scriptFunction?.node.takeUnretainedValue().compiled)
        #expect(forceCode.jitAttempted == true)
        #expect(forceCode.jitEntry != nil)
        #expect(forceCtx.interpreter.jitTelemetry.skippedFunctions == 0)
        #expect(forceCtx.interpreter.jitTelemetry.compiledFunctions >= 1)
    }

    @Test("Dynamic fallback-rate deoptimization clears jitEntry in .auto and preserves exact results")
    func dynamicFallbackRateDeopt() throws {
        // 100% statically native opcodes (compiles in .auto), but `add` runs on strings on every
        // iteration, triggering >128 slow fallbacks at >4x fast ticks so `.auto` deoptimizes mid-loop.
        let source = """
            function concatLoop(n) {
                let s = "";
                for (let i = 0; i < n; i++) {
                    s = s + "a";
                }
                return s.length;
            }
            const res = concatLoop(400);
            ({ fn: concatLoop, out: res });
            """

        let offCtx = JSContext(limits: JSExecutionLimits(jitMode: .off))
        defer { offCtx.invalidate() }
        let offRes = try offCtx.evaluate(source)
        let offOut = try offCtx.property("out", of: offRes)
        #expect(sameJSValue(offOut, .number(400)))

        let autoCtx = JSContext(limits: JSExecutionLimits(jitMode: .auto))
        defer { autoCtx.invalidate() }
        let autoRes = try autoCtx.evaluate(source)
        let autoOut = try autoCtx.property("out", of: autoRes)
        #expect(sameJSValue(offOut, autoOut))
        guard case .object(let autoFn) = try autoCtx.property("fn", of: autoRes) else {
            Issue.record("expected function")
            return
        }
        let autoCode = try #require(autoFn.scriptFunction?.node.takeUnretainedValue().compiled)
        #expect(autoCode.jitAttempted == true)
        #expect(autoCode.jitEntry == nil, "fallback-dominated hot loop must deoptimize in .auto")
        #expect(autoCtx.interpreter.jitTelemetry.compiledFunctions >= 1)
        #expect(autoCtx.interpreter.jitTelemetry.deoptimizedFunctions >= 1)

        // In .force, dynamic deoptimization is bypassed and jitEntry stays active.
        let forceCtx = JSContext(limits: JSExecutionLimits(jitMode: .force))
        defer { forceCtx.invalidate() }
        let forceRes = try forceCtx.evaluate(source)
        let forceOut = try forceCtx.property("out", of: forceRes)
        #expect(sameJSValue(offOut, forceOut))
        guard case .object(let forceFn) = try forceCtx.property("fn", of: forceRes) else {
            Issue.record("expected function")
            return
        }
        let forceCode = try #require(forceFn.scriptFunction?.node.takeUnretainedValue().compiled)
        #expect(forceCode.jitEntry != nil, ".force must bypass dynamic deoptimization")
        #expect(forceCtx.interpreter.jitTelemetry.deoptimizedFunctions == 0)
    }

    @Test(
        "Variable increment/decrement and resolved-variable ops cover local, closure, global, const, non-number"
    )
    func variableIncDecAndResolvedOps() throws {
        let source = """
            // 1. Top-level global var + lexical loop variable (`incrementVariable`/`postIncrementVariable`
            //    and `resolveVariable`/`setResolvedVariable`).
            const topEval = (0, eval)(
                "var total = 0; for (let i = 0; i < 400; i++) { if (i % 3) total = (total * 31 + i) | 0; } total;"
            );

            // 2. Global var pre/post inc/dec
            var g = 10;
            function bumpGlobalAll() {
                let a = ++g;
                let b = g++;
                let c = --g;
                let d = g--;
                return a + b * 2 + c * 3 + d * 4;
            }
            let gSum = 0;
            for (let i = 0; i < 100; i++) gSum += bumpGlobalAll();

            // 3. Closure variable pre/post inc/dec + compound assignment (`resolveAndGetVariable`/`setResolvedVariable`)
            function makeStepper(start) {
                let v = start;
                return function step(k) {
                    const p1 = v++;
                    const p2 = ++v;
                    const p3 = v--;
                    const p4 = --v;
                    v += k;
                    return p1 + p2 + p3 + p4 + v;
                };
            }
            const stepper = makeStepper(5);
            let cSum = 0;
            for (let i = 0; i < 100; i++) cSum += stepper(i & 3);

            // 4. Const increment/decrement must throw TypeError
            function incConst() {
                const c = 7;
                let errs = 0;
                try { ++c; } catch (e) { if (e instanceof TypeError) errs += 1; }
                try { c++; } catch (e) { if (e instanceof TypeError) errs += 2; }
                try { --c; } catch (e) { if (e instanceof TypeError) errs += 4; }
                try { c--; } catch (e) { if (e instanceof TypeError) errs += 8; }
                return errs + ":" + c;
            }
            let rConst = "";
            for (let i = 0; i < 80; i++) rConst = incConst();

            // 5. Non-number closure/global values (string, BigInt, object with valueOf)
            var strVar = "10";
            var bigVar = 5n;
            function bumpNonNumbers() {
                let s1 = ++strVar;
                let s2 = strVar--;
                strVar = "10";
                let b1 = ++bigVar;
                let b2 = bigVar--;
                let box = { valueOf() { return 20; } };
                function inner() {
                    let prev = box++;
                    return prev + ":" + box;
                }
                return s1 + "," + s2 + "," + b1 + "," + b2 + "," + inner();
            }
            let rNonNum = "";
            for (let i = 0; i < 80; i++) rNonNum = bumpNonNumbers();

            [topEval, g, gSum, cSum, rConst, rNonNum].join("|");
            """
        _ = try expectDifferential(source)
    }

    @Test("Inherited callNamed, prototype mutation invalidation, absent ICs, string switch, and for..of")
    func inheritedCallNamedAbsentAndStringSwitch() throws {
        let source = """
            // 1. Array.prototype push/pop/shift/unshift
            function arrayQueueOps() {
                const a = [];
                let sum = 0;
                for (let i = 0; i < 300; i++) a.push(i);
                for (let i = 0; i < 100; i++) sum += a.pop();
                for (let i = 0; i < 60; i++) {
                    sum += a.shift();
                    a.unshift(i);
                    a.shift();
                }
                return sum + a.length;
            }

            // 2. Prototype method mutation, setPrototypeOf, and own-property shadowing invalidation
            const protoA = { compute(x) { return x + 1; } };
            const protoB = { compute(x) { return x * 10; } };
            const inst = Object.create(protoA);
            function invoke(o, x) { return o.compute(x); }
            let mSum = 0;
            for (let i = 0; i < 90; i++) mSum += invoke(inst, i);
            protoA.compute = function(x) { return x + 100; };
            const afterMutate = invoke(inst, 5);
            Object.setPrototypeOf(inst, protoB);
            const afterSetProto = invoke(inst, 5);
            inst.compute = function(x) { return x - 3; };
            const afterShadow = invoke(inst, 5);

            // 3. Cached absent property IC + invalidation when property is later added on prototype
            const baseProto = {};
            const child = Object.create(baseProto);
            function readMissing(o) { return o.missing ?? -1; }
            let absSum = 0;
            for (let i = 0; i < 90; i++) absSum += readMissing(child);
            baseProto.missing = 77;
            const afterProtoAdd = readMissing(child);

            // 4. Inline-string and heap-string strict equality in switch & branches
            function switchStr(s) {
                switch (s) {
                case "add": return 1;
                case "remove": return 2;
                case "a-long-heap-string-over-14-bytes": return 3;
                case "": return 4;
                default: return 5;
                }
            }
            const keys = ["add", "remove", "a-long-heap-string-over-14-bytes", "", "other", 1, null, undefined];
            let swSum = 0;
            for (let i = 0; i < 120; i++) swSum += switchStr(keys[i % keys.length]);

            // 5. Dense-array for..of and 64-bit bitwise overflow edge cases
            function sumForOf(arr) {
                let s = 0;
                for (const v of arr) s = (s * 31 + v) | 0;
                return s;
            }
            const nums = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10];
            let foSum = 0;
            for (let i = 0; i < 80; i++) foSum = (foSum + sumForOf(nums)) | 0;
            const bitEdge = [
                (9007199254740991 | 0),
                (-9007199254740991 | 0),
                (9223372036854775808 | 0),
                (-9223372036854775808 | 0),
                (Infinity | 0),
                (-Infinity | 0),
                (NaN | 0),
                (4294967295 >>> 0),
                ~9223372036854775808
            ].join(",");

            [
                arrayQueueOps(),
                mSum,
                afterMutate,
                afterSetProto,
                afterShadow,
                absSum,
                afterProtoAdd,
                swSum,
                foSum,
                bitEdge
            ].join("|");
            """
        _ = try expectDifferential(source)
    }

    @Test("JSJITTelemetry tracks compiled, skipped, deoptimized, code bytes, compile time, and fallbacks")
    func jitTelemetryCounters() throws {
        let offCtx = JSContext(limits: JSExecutionLimits(jitMode: .off))
        defer { offCtx.invalidate() }
        _ = try offCtx.evaluate(
            "function f(n) { let s = 0; for (let i = 0; i < n; i++) s += i; return s; } f(500);"
        )
        #expect(offCtx.interpreter.jitTelemetry == JSJITTelemetry())

        let autoCtx = JSContext(limits: JSExecutionLimits(jitMode: .auto))
        defer { autoCtx.invalidate() }
        _ = try autoCtx.evaluate(
            """
            function hot(n) {
                let s = 0;
                for (let i = 0; i < n; i++) s += i;
                return s;
            }
            class Secret {
                #a = 1;
                #b = 2;
                #c = 3;
                swap() {
                    const t = this.#a;
                    this.#a = this.#b;
                    this.#b = this.#c;
                    this.#c = t;
                    return this.#a;
                }
            }
            const sec = new Secret();
            for (let i = 0; i < 350; i++) sec.swap();
            hot(1000);
            """
        )
        let stats = autoCtx.interpreter.jitTelemetry
        #expect(stats.compiledFunctions >= 1)
        #expect(stats.skippedFunctions >= 1)
        #expect(stats.emittedCodeBytes > 0)
        #expect(stats.compileTimeNanoseconds > 0)
        #expect(stats.summaryLine.hasPrefix("[jit] compiled="))
        #expect(stats.summaryLine.contains("skipped="))
        #expect(stats.summaryLine.contains("deopts="))
        #expect(stats.summaryLine.contains("fallbacks="))
    }

    @Test("Basic-block register cache invalidation across branches, exceptions, and slow paths")
    func blockCacheInvalidationBranchesExceptionsAndSlowPaths() throws {
        let source = """
            function branchJoin(x, flag) {
                let a = x + 1;
                let b = a * 2;
                let c = b - 3;
                if (flag) {
                    a = a + 10;
                    b = b ^ 5;
                } else {
                    a = a - 10;
                    c = c * 3;
                }
                return a + b + c;
            }
            function tryMidChain(x, shouldThrow) {
                let a = x + 5;
                let b = a * 3;
                let acc = 0;
                try {
                    acc = a + b;
                    if (shouldThrow) throw acc + 1;
                    acc = acc + (a << 2);
                } catch (e) {
                    acc = e + a + b;
                }
                return acc;
            }
            function slowMidChain(a, b, c) {
                let x = a + 1;
                let y = x * 2;
                let z = y + b; // slow string concat when b is string
                return String(z) + ":" + (x + y) + ":" + (c | 0);
            }
            let out = [];
            for (let i = 0; i < 300; i++) {
                out.push(branchJoin(i, (i & 1) === 0));
                out.push(tryMidChain(i, (i % 7) === 0));
            }
            out.push(slowMidChain(10, 5, 3));
            out.push(slowMidChain(10, "str", 1.5));
            out.push(slowMidChain(10, "hi", 1e20));
            out.join("|");
            """
        _ = try expectDifferential(source)
    }

    @Test("Chained bitwise ops, unsigned >>> 32-bit edge cases, and non-Int32 fallback mid-chain")
    func chainedBitwiseUnsignedAndFallback() throws {
        let source = """
            function chain(a, b) {
                let x = (a << 5) ^ (a >>> 3) ^ b;
                let y = (b + (x & 0xffff)) | (a & 7);
                x ^= ~y >> 2;
                let u1 = (x >>> 0) + 1;
                let u2 = (x >>> 1) ^ (y >>> 0);
                let u3 = (-1 >>> 0) + (0x80000000 >>> 0);
                return [x, y, u1, u2, u3].join(",");
            }
            function unsignedShifts(v) {
                let a = v >>> 0;
                let b = a + 1;          // materialize unsigned 32-bit via 64-bit scvtf
                let c = (v >>> 0) ^ 1;  // keep as 32-bit bit pattern across bitwise op
                let d = ((v | 0) >>> 0) + ((v << 0) >>> 0);
                let e = (v >>> 0) >>> 0;
                return [a, b, c, d, e].join(",");
            }
            function midChainFallback(a, b, c) {
                let t1 = (a ^ 0x55) << 1;
                let t2 = t1 | (b & 0xff);
                let t3 = t2 ^ (c | 0); // c can be NaN / 1.5 / 1e20 / string
                let t4 = (t3 >>> 0) + t1;
                return [t1, t2, t3, t4].join(",");
            }
            let out = [];
            for (let i = 0; i < 300; i++) {
                out.push(chain(i * 12345 - 50000, i * 6789));
            }
            const edges = [-1, 0, -0, 1, 0x7fffffff, 0x80000000, -0x80000000, 0xffffffff, -2];
            for (const v of edges) out.push(unsignedShifts(v));
            const bad = [0, 1.5, -2.7, NaN, Infinity, -Infinity, 1e20, -1e20, 9007199254740991, "42"];
            for (const c of bad) out.push(midChainFallback(0x1234, 0x5678, c));
            out.join("|");
            """
        let res = try expectDifferential(source)
        #expect(res.description.contains("4294967295"))
        #expect(res.description.contains("2147483648"))
    }

    @Test("Promoted inner loops cover OSR mid-execution, dynamic type bailout, and step/interruption exits")
    func promotedInnerLoopsOSRBailoutAndInterruption() throws {
        // 1. OSR mid-execution inside a pure numeric inner loop
        let osrSource = """
            function sumOSR(n) {
                let s = 0;
                let k = 1;
                for (let i = 0; i < n; i++) {
                    s += i * 2 + k;
                    k = (k + 3) & 255;
                }
                return s + k;
            }
            sumOSR(5000);
            """
        let osrVal = try expectDifferential(osrSource)
        #expect(sameJSValue(osrVal, .number(25_629_933)))

        // 2. Promoted loop bailout on dynamic type change at iteration 500 (number -> string)
        let bailoutSource = """
            function dynamicBailout(arr) {
                let acc = 0;
                let extra = 1;
                for (let i = 0; i < arr.length; i++) {
                    acc = acc + arr[i];
                    extra += 2;
                }
                return String(acc) + "|" + extra;
            }
            const items = [];
            for (let i = 0; i < 700; i++) items.push(i === 500 ? "SWITCH" : 1);
            dynamicBailout(items);
            """
        let bailVal = try expectDifferential(bailoutSource)
        #expect(bailVal.description.hasPrefix("500SWITCH111"))

        // 3. Promoted loop where a promoted variable starts non-numeric on iter 0 then becomes numeric
        let initLaterSource = """
            function initInside(n) {
                let x = "init";
                let sum = 0;
                for (let i = 0; i < n; i++) {
                    x = i * 3;
                    sum += x;
                }
                return sum + x;
            }
            initInside(1500);
            """
        _ = try expectDifferential(initLaterSource)

        // 4. Promoted loop step-limit & interruption exit (and outer catch sees exact loop state)
        var stepLimits = JSExecutionLimits(maximumSteps: 800)
        stepLimits.jitMode = .force
        let stepCtx = JSContext(limits: stepLimits)
        defer { stepCtx.invalidate() }
        #expect(throws: JSError.self) {
            _ = try stepCtx.evaluate(
                """
                function spin() {
                    let s = 0;
                    for (let i = 0; i < 1000000; i++) s += i;
                    return s;
                }
                spin();
                """
            )
        }

        var intLimits = JSExecutionLimits(maximumSteps: 10_000_000)
        intLimits.jitMode = .force
        let intCtx = JSContext(limits: intLimits)
        defer { intCtx.invalidate() }
        let polls = Atomic<Int>(0)
        intCtx.setInterruptionCheck {
            polls.wrappingAdd(1, ordering: .relaxed).newValue >= 4
        }
        #expect(throws: JSError.self) {
            _ = try intCtx.evaluate(
                """
                function hotSpin() {
                    let a = 1, b = 2;
                    for (let i = 0; i < 1000000; i++) {
                        a = (a + b) & 0xffff;
                        b = (b + i) & 0xffff;
                    }
                    return a + b;
                }
                hotSpin();
                """
            )
        }
        #expect(polls.load(ordering: .relaxed) >= 4)
    }

    @Test("Register aliasing (x += x, y = x++, x = x++) and polymorphic callNamed/getNamed match interpreter")
    func registerAliasingAndPolymorphicICs() throws {
        let source = """
            function aliasTest(seed) {
                let x = seed;
                x += x;
                x *= x;
                x ^= x;
                x = seed + 3;
                let y = x++;
                let z = x--;
                let self1 = x;
                self1 = self1++;
                let self2 = x;
                self2 = self2--;
                let w = seed + 1;
                w = w + w;
                w = w << (w & 3);
                return [x, y, z, self1, self2, w].join(",");
            }
            let aliasOut = [];
            for (let i = 0; i < 300; i++) aliasOut.push(aliasTest(i));

            // 2-way & 3-way polymorphic inherited method calls and property reads
            class A { constructor(v) { this.v = v; } calc() { return this.v * 2; } }
            class B { constructor(v) { this.v = v; this.extra = 1; } calc() { return this.v * 3 + 1; } }
            class C { constructor(v) { this.tag = 0; this.v = v; } calc() { return this.v * 5 + 2; } }
            const objs = [];
            for (let i = 0; i < 60; i++) {
                objs.push(i % 3 === 0 ? new A(i) : i % 3 === 1 ? new B(i) : new C(i));
            }
            function polySum(list) {
                let s = 0;
                for (let n = 0; n < 20; n++) {
                    for (let i = 0; i < list.length; i++) {
                        s += list[i].calc() + list[i].v;
                    }
                }
                return s;
            }
            aliasOut.slice(-5).join("|") + "|" + polySum(objs);
            """
        _ = try expectDifferential(source)
    }

    @Test("Cold-threshold non-compilation and fast deopt for non-looping fallback-heavy functions in .auto")
    func coldThresholdAndFastNonLoopDeopt() throws {
        // 1. Function called 200 times (< 256) must remain uncompiled in .auto.
        let coldCtx = JSContext(limits: JSExecutionLimits(jitMode: .auto))
        defer { coldCtx.invalidate() }
        guard
            case .object(let coldFn) = try coldCtx.evaluate(
                """
                function coldHelper(x) { return x * 2 + 1; }
                let total = 0;
                for (let i = 0; i < 200; i++) total += coldHelper(i);
                coldHelper;
                """
            )
        else {
            Issue.record("expected function")
            return
        }
        let coldCode = try #require(coldFn.scriptFunction?.node.takeUnretainedValue().compiled)
        #expect(coldCode.jitEntry == nil, "200 calls must stay below 256 .auto threshold")

        // 2. Non-looping function with string concat fallback deopts at 32 slow calls (not 128).
        let deoptCtx = JSContext(limits: JSExecutionLimits(jitMode: .auto))
        defer { deoptCtx.invalidate() }
        guard
            case .object(let fn) = try deoptCtx.evaluate(
                """
                function joinPair(a, b) { return a + b; }
                let acc = 0;
                // Warm with numbers past 256 so it compiles natively.
                for (let i = 0; i < 350; i++) acc += joinPair(i, 1);
                // Now hit 45 string slow calls with zero loops (jitFastTicks <= 2) -> must deopt at 32!
                for (let i = 0; i < 45; i++) acc += joinPair("a", "b").length;
                joinPair;
                """
            )
        else {
            Issue.record("expected function")
            return
        }
        let deoptCode = try #require(fn.scriptFunction?.node.takeUnretainedValue().compiled)
        #expect(deoptCode.jitAttempted == true)
        #expect(deoptCode.jitEntry == nil, "non-looping fallback-heavy function must deopt by 32 slow calls")
        #expect(deoptCode.callCount == UInt32.max, "deopted function must saturate callCount")
        #expect(deoptCtx.interpreter.jitTelemetry.deoptimizedFunctions >= 1)
    }

    @Test("Promoted loops preserve d8..d15 across leaf/promoting calls, builtins, getters, and for-of")
    func promotedLoopCallsGettersAndForOf() throws {
        let source = """
            function leafAdd(a, b) { return a + b; }
            function innerPromote(n) {
                let s = 0;
                for (let k = 0; k < n; k++) s += k * 1.5;
                return s;
            }
            const proto = {
                get doubled() { return this.v * 2; },
                get looped() {
                    let t = 0;
                    for (let j = 0; j < 4; j++) t += this.v + j;
                    return t;
                }
            };
            const items = [];
            for (let i = 0; i < 16; i++) items.push(Object.setPrototypeOf({ v: i + 1 }, proto));

            function runAll(rounds) {
                let acc = 0;
                for (let i = 0; i < rounds; i++) {
                    acc = leafAdd(acc, i) & 0x7fffffff;
                }
                let nested = 0;
                for (let i = 0; i < 40; i++) {
                    nested += innerPromote(6) + Math.sqrt(i + 1);
                }
                let gsum = 0;
                for (let i = 0; i < 320; i++) {
                    const obj = items[i & 15];
                    gsum += obj.doubled + (i % 17 === 0 ? obj.looped : 0);
                }
                let fsum = 0;
                for (let r = 0; r < 20; r++) {
                    for (const it of items) fsum += it.doubled;
                }
                // Sparse array hole in for..of must fall back cleanly to prototype.
                const sparse = [1, , 3];
                let ssum = 0;
                for (const x of sparse) ssum += x === undefined ? 10 : x;
                return [acc, Math.round(nested * 100), gsum, fsum, ssum].join("|");
            }
            let last = "";
            for (let t = 0; t < 4; t++) last = runAll(320);
            // Exception inside a promoted-loop callee must preserve outer spilled locals.
            function throwAt(limit) {
                function step(x) {
                    if (x === limit) throw new Error("stop:" + x);
                    return x + 1;
                }
                let total = 0;
                try {
                    for (let i = 0; i < 350; i++) total += step(i);
                } catch (e) {
                    return total + ":" + e.message;
                }
                return "none:" + total;
            }
            last + "|" + throwAt(290);
            """
        _ = try expectDifferential(source)
    }

    @Test("Call forwarding, applyElements, spread, bound, closures, destructuring, templates, and for-in")
    func callForwardingSpreadClosuresDestructuringAndTemplates() throws {
        let source = """
            // Self-recursion + distinct closures sharing bytecode must keep distinct scopes.
            function makeAdder(bias) {
                function rec(n) { return n <= 0 ? bias : rec(n - 1) + 1; }
                return rec;
            }
            const addA = makeAdder(10), addB = makeAdder(100);
            let recOut = 0;
            for (let i = 0; i < 300; i++) recOut += (i & 1 ? addA(4) : addB(4));

            // Function.prototype.call, applyElements, overridden apply, spread, and bound calls.
            function mix(a, b) { return this.k + a * 3 + b; }
            const box = { k: 5 };
            const bound1 = mix.bind(box, 2);
            const bound2 = bound1.bind({ k: 99 });
            const customApply = { apply(ctx, args) { return ctx.k + args.length * 10 + args[0]; } };
            let fwdOut = 0;
            for (let i = 0; i < 320; i++) {
                fwdOut += mix.call(box, i & 7, 1)
                    + mix.apply(box, [i & 7, 2])
                    + bound1(i & 7)
                    + bound2(i & 7)
                    + customApply.apply(box, [i & 3, 9]);
            }

            // arguments[i], rest params, single-spread direct builtin, empty spread, multi spread.
            function sumArgs() {
                let s = 0;
                for (let i = 0; i < arguments.length; i++) s += arguments[i];
                return s;
            }
            const restFn = (head, ...tail) => head + tail.length + (tail[0] || 0);
            const nums = [3, 9, 2, 7];
            const empty = [];
            let spreadOut = 0;
            for (let i = 0; i < 300; i++) {
                spreadOut += sumArgs(i & 7, 1, 2)
                    + restFn(i & 7, 4, 5)
                    + sumArgs(...nums, i & 3)
                    + Math.max(...nums)
                    + (Math.max(...empty) === -Infinity ? 1 : 0);
            }

            // Loop captures (pushScope/copyScope/popScope/newFunction) + leaveScopes on return.
            function makeClosed(base) {
                let n = base;
                return () => ++n;
            }
            const fns = [];
            for (let i = 0; i < 300; i++) fns.push(() => i);
            let capOut = 0;
            for (const f of fns) capOut += f();
            for (let i = 0; i < 300; i++) {
                const inc = makeClosed(i & 3);
                capOut += inc() + inc();
            }

            // Defaults, object/array destructuring (requireObject, iteratorValue end, iteratorClose).
            function destr({ x = 1, y: { z = 2 } = {} } = {}, [a, , b = 3] = [4, 5], k = x + a) {
                return x + z + a + b + k;
            }
            let dOut = 0;
            for (let i = 0; i < 300; i++) {
                dOut += destr() + destr({ x: i & 7 }) + destr({ y: { z: i & 3 } }, [i & 7, 0, 1]);
            }
            let closedCount = 0;
            const closable = {
                [Symbol.iterator]() {
                    let i = 0;
                    return {
                        next() { return { value: i++, done: i > 5 }; },
                        return() { closedCount++; return { done: true }; }
                    };
                }
            };
            const [firstOnly] = closable;

            // Tagged templates, appendSubstitution, string .length, inline-string ===, for-in.
            function tag(strs, ...vals) { return strs.raw.length + strs[0].length + vals[0]; }
            const recObj = { a: 1, b: 2, c: 3 };
            let tplOut = 0;
            for (let i = 0; i < 300; i++) {
                const s = `v=${i & 7}:${(i & 3) * 2}`;
                const eq = (s === "v=0:0") ? 1 : 0;
                const ne = (s !== "v=0:0") ? 1 : 0;
                tplOut += tag`p${i & 7}q` + s.length + eq + ne;
                for (const k in recObj) tplOut += recObj[k];
            }
            [recOut, fwdOut, spreadOut, capOut, dOut, firstOnly, closedCount, tplOut].join("|");
            """
        _ = try expectDifferential(source)
    }

    @Test(
        "Getters and chained methods can return their receiver",
        arguments: [JSJITMode.off, .baseline, .auto, .force]
    )
    func returningReceiverFromGettersAndMethods(_ mode: JSJITMode) throws {
        let context = JSContext(limits: JSExecutionLimits(jitMode: mode))
        defer { context.invalidate() }
        let result = try context.evaluate(
            """
            class Builder {
                constructor() { this.count = 0; }
                begin() { return this; }
                add() {
                    try { this.done = false; } finally { this.count++; }
                    return this;
                }
                end() { return this; }
                run() { return this.begin().add().end(); }
                get current() { return this; }
            }
            const b = new Builder();
            for (let i = 0; i < 2000; i++) {
                if (b.run() !== b) throw new Error("lost method receiver");
                if (b.current !== b) throw new Error("lost getter receiver");
            }
            b.count;
            """
        )
        #expect(result.description == "2000")
    }

    @Test("A built-in called with a spread array acts on the receiver of the call")
    func spreadCallOfBuiltInKeepsReceiver() throws {
        let source = """
            function append(target, source) { return target.push(...source); }
            // An element that leaves the front of an array keeps its place in front of the others.
            const removed = [];
            const shortened = [removed, 1, 2];
            shortened.shift();
            const whole = [3, 4, 5];
            const out = [];
            let lengths = 0;
            for (let i = 0; i < 300; i++) {
                const target = [i];
                lengths += append(target, shortened) + append(target, whole) + append(target, target);
                if (i === 299) out.push(target.join(","));
            }
            out.push(lengths, removed.length, shortened.join(","), whole.join(","));
            out.join("|");
            """
        let result = try expectDifferential(source)
        #expect(result.description == "299,1,2,3,4,5,299,1,2,3,4,5|6300|0|1,2|3,4,5")
    }

    @Test("JSFrame/JSFunction/JSBytecode B4 metadata offsets and .auto skip rules")
    func b4MetadataAndAutoSkipRules() throws {
        let offsets = JSJITOffsets.shared
        #expect(offsets.frame.callerNativeResume == MemoryLayout<JSFrame>.offset(of: \.callerNativeResume)!)
        #expect(
            offsets.function.forwarding > 0 && offsets.function.forwarding < offsets.function.instanceSize
        )
        #expect(
            offsets.bytecode.jitUsesCalleeSavedFP > 0
                && offsets.bytecode.jitUsesCalleeSavedFP < offsets.bytecode.instanceSize
        )

        // Functions with `with` statements or pure-yield generators are skipped in `.auto`.
        let ctx = JSContext(limits: JSExecutionLimits(jitMode: .auto))
        defer { ctx.invalidate() }
        guard
            case .object(let arr) = try ctx.evaluate(
                """
                function withFn(o) {
                    var s = 0;
                    for (var i = 0; i < 50; i++) with (o) { a = a + 1; s += a; }
                    return s;
                }
                function* genFn(n) {
                    for (let i = 0; i < n; i++) yield i;
                }
                const obj = { a: 0 };
                for (let k = 0; k < 300; k++) {
                    withFn(obj);
                    for (const v of genFn(4)) {}
                }
                [withFn, genFn];
                """
            )
        else {
            Issue.record("expected array")
            return
        }
        guard case .object(let withFn) = arr.elements[0],
            case .object(let genFn) = arr.elements[1]
        else {
            Issue.record("expected function objects")
            return
        }
        let withCode = try #require(withFn.scriptFunction?.node.takeUnretainedValue().compiled)
        let genCode = try #require(genFn.scriptFunction?.node.takeUnretainedValue().compiled)
        #expect(withCode.jitEntry == nil, "with-statement function must be skipped in .auto")
        #expect(withCode.callCount == UInt32.max, "skipped function must saturate callCount")
        #expect(genCode.jitEntry == nil, "pure-yield generator must be skipped in .auto")
        #expect(genCode.callCount == UInt32.max, "skipped generator must saturate callCount")
    }

    @Test("Tier-2 loop-carried global promotion, bounds elimination, and speculative rem/borrow parity")
    func tier2LoopGlobalBoundsRemAndBorrowParity() throws {
        // 1. Loop-carried global variable promotion with conditional updates, post-loop read,
        //    and non-writable global property deoptimization.
        let globalSource = """
            var acc = 0;
            function runEvalLoop() {
                return (0, eval)("var gTotal = 0; for (let i = 0; i < 600; i++) { if (i % 3) gTotal = (gTotal * 31 + i) | 0; } gTotal;");
            }
            for (let r = 0; r < 60; r++) acc = (acc + runEvalLoop()) | 0;
            Object.defineProperty(globalThis, "gFrozen", { value: 7, writable: false, configurable: true });
            function writeFrozen(n) {
                for (let i = 0; i < n; i++) {
                    if (i === 5) gFrozen = i;
                }
                return gFrozen;
            }
            let frozenSum = 0;
            for (let r = 0; r < 120; r++) frozenSum += writeFrozen(10);
            [acc, frozenSum].join("|");
            """
        let globalResult = try expectDifferential(globalSource)
        #expect(globalResult.description == "1146342624|840")

        // 2. Counted loop bounds-check elimination (i, i - 1, constant bound, and early break safety).
        let boundsSource = """
            function stepArray(a) {
                for (let n = 0; n < 4; n++) {
                    for (let i = 1; i < a.length; i++) {
                        a[i] = (a[i - 1] + i * n) & 0xffff;
                    }
                }
                return a[a.length - 1];
            }
            function earlyBreakSum(a) {
                let s = 0;
                for (let i = 0; i < 50; i++) {
                    if (i === a.length) break;
                    s += a[i];
                }
                return s;
            }
            let total = 0;
            for (let r = 0; r < 80; r++) {
                const arr = new Array(32).fill(1);
                total += stepArray(arr) + earlyBreakSum([2, 4, 6]);
            }
            total;
            """
        _ = try expectDifferential(boundsSource)

        // 3. Speculative remainder (including -0.0 and BigInt deopt), branch-guarded borrowed
        //    dense-element loads (with non-object deopt), and generic JS call forwarding.
        let miscSource = """
            function remCheck(x, y, flag) {
                let s = 0;
                for (let i = 0; i < 40; i++) {
                    if (flag) {
                        const r = x % y;
                        s += (typeof r === "bigint") ? Number(r) : (Object.is(r, -0) ? -100 : r);
                    }
                }
                return s;
            }
            function pairSum(list) {
                let s = 0;
                for (let i = 0; i < list.length; i++) {
                    const a = list[i];
                    for (let j = i + 1; j < list.length; j++) {
                        s += a.v + list[j].v;
                    }
                }
                return s;
            }
            const helper = { make(a, b) { return this.base + a + (b || 0); }, base: 5 };
            function callHelper(n) {
                let s = 0;
                for (let i = 0; i < n; i++) s += helper.make(i, 2, 99) + helper.make(i);
                return s;
            }
            let out = 0;
            const objs = [{ v: 1 }, { v: 2 }, { v: 3 }, { v: 4 }];
            for (let r = 0; r < 100; r++) {
                out += remCheck(17, 5, r > 80);
                out += pairSum(objs);
                out += callHelper(8);
            }
            out += remCheck(-6, 3, true);
            out += remCheck(11n, 4n, true);
            out += pairSum([99]);
            out;
            """
        _ = try expectDifferential(miscSource)
    }
}
