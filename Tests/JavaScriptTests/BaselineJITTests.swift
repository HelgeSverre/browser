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
                let nots = [
                    !0, !-0, !NaN, !1, !-1, !Infinity,
                    !true, !false, !null, !undefined, !"", !"hi", !{}
                ].map(v => v ? 1 : 0).join(",");
                return [x, y, z, w, n, p, r, c, c1, c2, c3, c4, s, s2, nots].join("|");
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
        // Cold call (< 64): should not compile or allocate MAP_JIT slabs yet.
        _ = try autoCtx.evaluate("addOne(1);")
        let code = try #require(fn.scriptFunction?.node.takeUnretainedValue().compiled)
        #expect(code.jitEntry == nil)
        #expect(autoCtx.interpreter.jitCodePool == nil)

        // Warm past 64 calls: should compile and populate jitEntry + jitOffsets.
        let sum = try autoCtx.evaluate(
            """
            let s = 0;
            for (let i = 0; i < 100; i++) s += addOne(i);
            s;
            """
        )
        #expect(sameJSValue(sum, .number(5050)))
        #expect(code.jitEntry != nil)
        #expect(code.jitOffsets != nil)
        #expect(autoCtx.interpreter.jitCodePool != nil)

        // 2. Single-call OSR loop tier-up under .auto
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
        #expect(loopCode.jitEntry != nil, "single call with hot loop must OSR-compile")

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
}
