import Foundation
import Testing

@testable import JavaScript

@Suite("Tier-2 ARM64 JIT Execution", .serialized)
struct Tier2ExecutionTests {
    // MARK: - Helpers

    private func makeTier2Context(maximumSteps: Int = 50_000_000) -> JSContext {
        JSContext(limits: JSExecutionLimits(maximumSteps: maximumSteps, jitMode: .tier2))
    }

    private func expectString(
        _ value: JSValue,
        _ expected: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        if case .string(let s) = value {
            #expect(s.text == expected, sourceLocation: sourceLocation)
        } else {
            Issue.record("expected string \"\(expected)\", got \(value)", sourceLocation: sourceLocation)
        }
    }

    private func expectNumber(
        _ value: JSValue,
        _ expected: Double,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        if case .number(let n) = value {
            #expect(n == expected, sourceLocation: sourceLocation)
        } else {
            Issue.record("expected number \(expected), got \(value)", sourceLocation: sourceLocation)
        }
    }

    // MARK: - 1. RegAlloc Parallel-Copy Cycle-Breaking

    #if arch(arm64) && os(macOS)
        @Test("Tier2RegAlloc breaks 2-cycle, 3-cycle, and chain+cycle parallel copies cleanly")
        func parallelCopyCycleBreaking() {
            // 2-cycle swap: x8 <- x9, x9 <- x8
            let swapMoves = Tier2RegAlloc.resolveScalarParallelCopies(
                [(dst: .gpr(.x8), src: .gpr(.x9)), (dst: .gpr(.x9), src: .gpr(.x8))],
                scratch: .gpr(.x16),
                isFloat: false
            )
            var state: [Tier2RegAlloc.Location: Int] = [.gpr(.x8): 10, .gpr(.x9): 20]
            for m in swapMoves {
                if case .scalarMove(let dst, let src, false) = m {
                    state[dst] = state[src]
                }
            }
            #expect(state[.gpr(.x8)] == 20)
            #expect(state[.gpr(.x9)] == 10)

            // 3-cycle + external chain: x11 <- x8, x8 <- x9, x9 <- x10, x10 <- x8
            let cycle3Moves = Tier2RegAlloc.resolveScalarParallelCopies(
                [
                    (dst: .gpr(.x11), src: .gpr(.x8)),
                    (dst: .gpr(.x8), src: .gpr(.x9)),
                    (dst: .gpr(.x9), src: .gpr(.x10)),
                    (dst: .gpr(.x10), src: .gpr(.x8)),
                ],
                scratch: .gpr(.x16),
                isFloat: false
            )
            var s3: [Tier2RegAlloc.Location: Int] = [
                .gpr(.x8): 1, .gpr(.x9): 2, .gpr(.x10): 3, .gpr(.x11): 99,
            ]
            for m in cycle3Moves {
                if case .scalarMove(let dst, let src, false) = m {
                    s3[dst] = s3[src]
                }
            }
            #expect(s3[.gpr(.x11)] == 1)
            #expect(s3[.gpr(.x8)] == 2)
            #expect(s3[.gpr(.x9)] == 3)
            #expect(s3[.gpr(.x10)] == 1)

            // Tagged slot swap + acyclic fan-out: slot32 <- slot0, slot0 <- slot16, slot16 <- slot0
            let taggedMoves = Tier2RegAlloc.resolveTaggedParallelCopies([
                (dst: 32, src: 0),
                (dst: 0, src: 16),
                (dst: 16, src: 0),
            ])
            var slots: [Int: String] = [0: "alpha", 16: "beta", 32: "old"]
            for m in taggedMoves {
                switch m {
                case .taggedCopy(let d, let s):
                    slots[d] = slots[s]
                case .taggedRotateCycle(let cycle):
                    let tmp = slots[cycle[0]]!
                    for i in 0..<(cycle.count - 1) {
                        slots[cycle[i]] = slots[cycle[i + 1]]!
                    }
                    slots[cycle[cycle.count - 1]] = tmp
                case .scalarMove:
                    Issue.record("unexpected scalar move in tagged resolver")
                }
            }
            #expect(slots[32] == "alpha")
            #expect(slots[0] == "beta")
            #expect(slots[16] == "alpha")
        }

        @Test("ARM64Assembler fjcvtzs and smull execute exact ECMAScript ToInt32 and 64-bit multiply")
        func arm64NewEncodingsExecution() throws {
            guard JSJITCodePool.isSupported else { return }
            let pool = JSJITCodePool()

            // Test fjcvtzs: (Double) -> Int64 packing (exactFlag << 32) | UInt32(int32Result)
            var asm = ARM64Assembler()
            asm.fjcvtzs(.x0, .d0)
            asm.cset(.x1, .eq, width: .w32)
            asm.orr(.x0, .x0, .x1, shift: .lsl, amount: 32)
            asm.ret()
            let fnPtr = try #require(pool.emit(asm.finish()))
            let fn = unsafeBitCast(fnPtr, to: (@convention(c) (Double) -> UInt64).self)

            func checkFJCVTZS(_ input: Double, expectedVal: Int32, expectedExact: Bool) {
                let packed = fn(input)
                let val = Int32(bitPattern: UInt32(truncatingIfNeeded: packed))
                let exact = (packed >> 32) != 0
                #expect(val == expectedVal, "fjcvtzs(\(input)) value mismatch")
                #expect(exact == expectedExact, "fjcvtzs(\(input)) exact flag mismatch")
            }

            checkFJCVTZS(0.0, expectedVal: 0, expectedExact: true)
            checkFJCVTZS(-0.0, expectedVal: 0, expectedExact: false)
            checkFJCVTZS(42.0, expectedVal: 42, expectedExact: true)
            checkFJCVTZS(Double(Int32.max), expectedVal: Int32.max, expectedExact: true)
            checkFJCVTZS(Double(Int32.min), expectedVal: Int32.min, expectedExact: true)
            checkFJCVTZS(1.5, expectedVal: 1, expectedExact: false)
            checkFJCVTZS(.nan, expectedVal: 0, expectedExact: false)
            checkFJCVTZS(.infinity, expectedVal: 0, expectedExact: false)
            checkFJCVTZS(Double(Int32.max) + 1.0, expectedVal: Int32.min, expectedExact: false)
            checkFJCVTZS(4294967296.0, expectedVal: 0, expectedExact: false)

            // Test smull: (Int32, Int32) -> Int64
            var mulAsm = ARM64Assembler()
            mulAsm.smull(.x0, .x0, .x1)
            mulAsm.ret()
            let mulPtr = try #require(pool.emit(mulAsm.finish()))
            let mulFn = unsafeBitCast(mulPtr, to: (@convention(c) (Int32, Int32) -> Int64).self)
            #expect(mulFn(100_000, 100_000) == 10_000_000_000)
            #expect(mulFn(-100_000, 50_000) == -5_000_000_000)
        }
    #endif

    // MARK: - 2. Unboxed Int32 Loops & Signed Overflow Deopt

    @Test("Loops at function entry carry changed arguments across iterations")
    func loopsAtFunctionEntry() throws {
        let context = makeTier2Context(maximumSteps: 100_000)
        defer { context.invalidate() }

        let result = try context.evaluate(
            """
            function reduceToZero(left, step) {
                do { left -= step; } while (left > 0);
                return left;
            }
            function accumulate(n, total) {
                while (n > 0) {
                    total += n;
                    n--;
                }
                return total;
            }
            for (let k = 0; k < 24; ++k) {
                reduceToZero(48, 2);
                accumulate(30, 1);
            }
            [reduceToZero(17, 3), reduceToZero(0, 2), accumulate(9, 4), accumulate(0, 8)].join(":");
            """
        )
        expectString(result, "-1:-2:49:8")
        #if arch(arm64) && os(macOS)
            #expect(context.interpreter.jitTelemetry.tier2CompiledFunctions >= 2)
        #endif
    }

    @Test("Promoting a loop at function entry preserves live locals across the switch")
    func entryLoopKeepsLocalDuringPromotion() throws {
        let context = JSContext(limits: JSExecutionLimits(maximumSteps: 500_000, jitMode: .auto))
        defer { context.invalidate() }

        let result = try context.evaluate(
            """
            function countSteps(n) {
                var count;
                do { count = (count | 0) + 1; } while (--n > 0);
                return count;
            }
            let total = 0;
            for (let i = 0; i < 100; ++i) total += countSteps(500, 11);
            total + ":" + countSteps(9, 42);
            """
        )
        expectString(result, "50000:9")
    }

    @Test("Tier-2 compiles unboxed i32 loops and deoptimizes cleanly on signed Int32 overflow")
    func int32LoopAndOverflowDeopt() throws {
        let context = makeTier2Context()
        defer { context.invalidate() }

        let result = try context.evaluate(
            """
            function sumRange(start, count) {
                let acc = start;
                for (let i = 0; i < count; i++) {
                    acc = acc + i;
                }
                return acc;
            }
            // Warm up in i32 range so Tier-2 compiles with unboxed addI32
            let warm = 0;
            for (let k = 0; k < 20; k++) {
                warm = sumRange(0, 2000);
            }
            // Now trigger signed Int32 overflow inside the compiled Tier-2 loop!
            const overflowed = sumRange(2147483600, 200);
            // Also test mulI32 overflow and -0.0 deopt
            function scale(a, b) {
                let s = 0;
                for (let i = 0; i < 1500; i++) {
                    s = (a * b) + (i & 3);
                }
                return s;
            }
            for (let k = 0; k < 20; k++) scale(10, 20);
            const bigMul = scale(100000, 100000);
            const negZeroMul = Object.is(scale(-1, 0), 3) && Object.is((function negZ(x, y) {
                let r = 1;
                for (let i = 0; i < 1500; i++) r = x * y;
                return r;
            })(-5, 0), -0);
            [warm, overflowed, bigMul, negZeroMul].join(",");
            """
        )
        // sum(0..<2000) = 1999 * 2000 / 2 = 1999000
        // 2147483600 + sum(0..<200) = 2147483600 + 19900 = 2147503500
        // 100000 * 100000 + (1499 & 3) = 10000000003
        expectString(result, "1999000,2147503500,10000000003,true")
        #if arch(arm64) && os(macOS)
            #expect(context.interpreter.jitTelemetry.tier2CompiledFunctions >= 2)
            #expect(context.interpreter.jitTelemetry.tier2DeoptimizedFunctions >= 2)
        #endif
    }

    // MARK: - 3. Unboxed Float64 Math (including -0.0 and NaN)

    @Test("Tier-2 executes unboxed f64 arithmetic and preserves -0.0 and NaN comparison semantics")
    func float64MathNegativeZeroAndNaN() throws {
        let context = makeTier2Context()
        defer { context.invalidate() }

        let result = try context.evaluate(
            """
            function computeF64(n, initX, initY) {
                let x = initX;
                let y = initY;
                for (let i = 1; i < n; i++) {
                    x = x * 1.0005 + y / (i + 0.5) - 0.125;
                    y = (x * 0.25) + 1.5;
                    if (y > 50.0) y = y - 50.0;
                }
                return x + y;
            }
            let r1 = 0;
            for (let k = 0; k < 20; k++) r1 = computeF64(500, 0.5, 1.5);

            function nanChecks(a, b) {
                let count = 0;
                for (let i = 0; i < 400; i++) {
                    if (a < b) count += 1;
                    if (a <= b) count += 2;
                    if (a > b) count += 4;
                    if (a >= b) count += 8;
                    if (a === b) count += 16;
                    if (a !== b) count += 32;
                }
                return count;
            }
            for (let k = 0; k < 20; k++) nanChecks(1.5, 2.5);
            const nanRes = nanChecks(NaN, 1.5); // only !== is true -> 400 * 32 = 12800
            const negZeroEq = nanChecks(-0.0, 0.0); // <=, >=, === -> (2 + 8 + 16) * 400 = 10400

            function negZeroProd(a, b) {
                let r = 0.0;
                for (let i = 0; i < 400; i++) r = a * b;
                return r;
            }
            for (let k = 0; k < 20; k++) negZeroProd(1.5, 2.5);
            const isNegZero = Object.is(negZeroProd(-2.5, 0.0), -0.0);

            [Math.round(r1 * 1000), nanRes, negZeroEq, isNegZero].join(",");
            """
        )

        // Compute independent expected value in `.off` interpreter for r1.
        let refCtx = JSContext(limits: JSExecutionLimits(jitMode: .off))
        defer { refCtx.invalidate() }
        let refVal = try refCtx.evaluate(
            """
            function computeF64(n, initX, initY) {
                let x = initX;
                let y = initY;
                for (let i = 1; i < n; i++) {
                    x = x * 1.0005 + y / (i + 0.5) - 0.125;
                    y = (x * 0.25) + 1.5;
                    if (y > 50.0) y = y - 50.0;
                }
                return Math.round((x + y) * 1000);
            }
            computeF64(500, 0.5, 1.5);
            """
        )
        guard case .number(let expectedRounded) = refVal else {
            Issue.record("expected numeric reference")
            return
        }
        expectString(result, "\(Int(expectedRounded)),12800,10400,true")
        #if arch(arm64) && os(macOS)
            #expect(context.interpreter.jitTelemetry.tier2CompiledFunctions >= 3)
        #endif
    }

    // MARK: - 4. Monomorphic Property ICs & Shape-Change Deopt

    @Test("Tier-2 specializes monomorphic own property loads/stores and deopts on shape change")
    func monomorphicPropertyICAndShapeDeopt() throws {
        let context = makeTier2Context()
        defer { context.invalidate() }

        let result = try context.evaluate(
            """
            function stepPoint(p, n) {
                let total = 0;
                for (let i = 0; i < n; i++) {
                    p.x = p.x + 1;
                    p.y = p.y + 2;
                    total = total + p.x + p.y;
                }
                return total;
            }
            const ptA = { x: 0, y: 0 };
            for (let k = 0; k < 20; k++) {
                ptA.x = 0; ptA.y = 0;
                stepPoint(ptA, 400);
            }
            ptA.x = 1; ptA.y = 2;
            const monoSum = stepPoint(ptA, 10);

            // Different property order -> different shapeID -> triggers guardShape deopt!
            const ptB = { z: 99, y: 2, x: 1 };
            const polySum = stepPoint(ptB, 10);
            [monoSum, ptA.x, ptA.y, polySum, ptB.x, ptB.y, ptB.z].join(",");
            """
        )
        // Starting x=1,y=2: i=0 -> x=2,y=4 (6); ...; i=9 -> x=11,y=22 (33); sum = 3*(2+3+...+11) = 3*65 = 195
        expectString(result, "195,11,22,195,11,22,99")
        #if arch(arm64) && os(macOS)
            #expect(context.interpreter.jitTelemetry.tier2CompiledFunctions >= 1)
            #expect(context.interpreter.jitTelemetry.tier2DeoptimizedFunctions >= 1)
        #endif
    }

    // MARK: - 5. Dense Array & TypedArray + Bounds-Check Deopt

    @Test("Tier-2 optimizes dense array and TypedArray loops with bounds-check deopt")
    func denseArrayAndTypedArrayWithBoundsDeopt() throws {
        let context = makeTier2Context()
        defer { context.invalidate() }

        let result = try context.evaluate(
            """
            function sumDense(arr, limit) {
                let s = 0;
                for (let i = 0; i < limit; i++) {
                    s = s + arr[i];
                }
                return s;
            }
            const dense = [];
            for (let i = 0; i < 128; i++) dense.push(i + 1);
            let denseWarm = 0;
            for (let k = 0; k < 30; k++) denseWarm = sumDense(dense, 128);
            // Out-of-bounds read returns undefined -> s + undefined = NaN after bounds-check deopt!
            const denseOOB = Number.isNaN(sumDense(dense, 130));

            function dotTyped(a, b, n) {
                let acc = 0.0;
                for (let i = 0; i < n; i++) {
                    acc = acc + a[i] * b[i];
                }
                return acc;
            }
            const fa = new Float64Array(128);
            const fb = new Float64Array(128);
            for (let i = 0; i < 128; i++) { fa[i] = i * 0.5; fb[i] = 2.0; }
            let dotWarm = 0;
            for (let k = 0; k < 30; k++) dotWarm = dotTyped(fa, fb, 128);

            // Int32Array write + read + out-of-bounds deopt
            function fillAndSumI32(arr, n) {
                for (let i = 0; i < n; i++) arr[i] = (i * 3) + 1;
                let s = 0;
                for (let i = 0; i < n; i++) s = s + arr[i];
                return s;
            }
            const i32 = new Int32Array(128);
            let i32Warm = 0;
            for (let k = 0; k < 30; k++) i32Warm = fillAndSumI32(i32, 128);
            // Trigger guardBounds deopt by passing n > arr.length
            const i32OOB = Number.isNaN(fillAndSumI32(i32, 130));

            // Float32Array & Uint8ClampedArray checks
            function clampWrite(u8, n) {
                for (let i = 0; i < n; i++) u8[i] = i * 5 - 10;
                let s = 0;
                for (let i = 0; i < n; i++) s += u8[i];
                return s;
            }
            const u8c = new Uint8ClampedArray(64);
            let clampRes = 0;
            for (let k = 0; k < 50; k++) clampRes = clampWrite(u8c, 64);

            [denseWarm, denseOOB, dotWarm, i32Warm, i32OOB, clampRes].join(",");
            """
        )

        // denseWarm = 128 * 129 / 2 = 8256
        // dotWarm = sum(i * 0.5 * 2.0 for i in 0..<128) = 127 * 128 / 2 = 8128
        // i32Warm = sum(3*i + 1 for i in 0..<128) = 3 * 8128 + 128 = 24512
        var expectedClamp = 0
        for i in 0..<64 {
            expectedClamp += min(max(i * 5 - 10, 0), 255)
        }
        expectString(result, "8256,true,8128,24512,true,\(expectedClamp)")
        #if arch(arm64) && os(macOS)
            #expect(context.interpreter.jitTelemetry.tier2CompiledFunctions >= 3)
            #expect(context.interpreter.jitTelemetry.tier2DeoptimizedFunctions >= 2)
        #endif
    }

    // MARK: - 6. Multi-Level Speculative Inlining + Inner Callee Deopt

    @Test(
        "Tier-2 performs multi-level speculative inlining and reconstructs exact nested frames on inner deopt"
    )
    func multiLevelInliningAndInnerCalleeDeopt() throws {
        let context = makeTier2Context()
        defer { context.invalidate() }

        let result = try context.evaluate(
            """
            function leaf(x, y) {
                return x + y;
            }
            function mid(a, b) {
                const first = leaf(a, 10);
                const second = leaf(b, 20);
                return first + second;
            }
            function outer(p, q, n) {
                let acc = 0;
                for (let i = 0; i < n; i++) {
                    acc = mid(p, q);
                }
                return acc;
            }
            // Warm up outer -> mid -> leaf with i32 values so outer inlines mid & leaf!
            let warm = 0;
            for (let k = 0; k < 25; k++) {
                warm = outer(3, 4, 300);
            }
            // Now pass a string for `q`! `leaf(a, 10)` succeeds with 13, then inner `leaf("hi", 20)`
            // fails guardInt32 inside the doubly-inlined callee! Deopt must materialize:
            //   outer (loop i=0, p=3, q="hi", n=1) -> mid (first=13, b="hi") -> leaf (x="hi", y=20)
            // returning "13hi20"!
            const deoptResult = outer(3, "hi", 1);
            [warm, deoptResult].join("|");
            """
        )
        // warm = (3 + 10) + (4 + 20) = 37
        // deoptResult: first = 13, second = "hi" + 20 = "hi20", first + second = "13hi20"
        expectString(result, "37|13hi20")
        #if arch(arm64) && os(macOS)
            #expect(context.interpreter.jitTelemetry.tier2CompiledFunctions >= 1)
            #expect(context.interpreter.jitTelemetry.tier2InlinedCalls >= 1)
            #expect(context.interpreter.jitTelemetry.tier2DeoptimizedFunctions >= 1)
        #endif
    }

    // MARK: - 7. Scalar-Replaced Destructuring Swap `[a, b] = [b, a]`

    @Test(
        "Tier-2 scalar-replaces [a, b] = [b, a] swaps and deopts if Array.prototype[Symbol.iterator] changes"
    )
    func destructuringSwapAndIteratorGuardDeopt() throws {
        let context = makeTier2Context()
        defer { context.invalidate() }

        let result = try context.evaluate(
            """
            function swapLoop(n) {
                let a = 1;
                let b = 2;
                for (let i = 0; i < n; i++) {
                    [a, b] = [b, a + 1];
                }
                return a * 10000 + b;
            }
            let warm = 0;
            for (let k = 0; k < 25; k++) {
                warm = swapLoop(400);
            }

            // Now tamper with Array.prototype[Symbol.iterator] -> guardArrayIteratorIntact MUST deopt!
            const origIter = Array.prototype[Symbol.iterator];
            let customCalls = 0;
            Array.prototype[Symbol.iterator] = function () {
                customCalls++;
                return origIter.call(this);
            };
            const afterTamper = swapLoop(5);
            Array.prototype[Symbol.iterator] = origIter;
            [warm, afterTamper, customCalls].join(",");
            """
        )
        // Trace swapLoop(n):
        // start: a=1, b=2
        // i=0: a=2, b=2
        // i=1: a=2, b=3
        // i=2: a=3, b=3
        // i=3: a=3, b=4
        // i=4: a=4, b=4 -> after 5 steps: a=4, b=4 -> 40004
        // After 400 steps (even): a = 1 + 200 = 201, b = 2 + 200 = 202? Let's trace:
        // After k=2m steps: a = 1+m, b = 2+m -> k=0:(1,2), k=2:(2,3), k=4:(3,4), k=400:(201,202) -> 2010202!
        // k=5: from (3,4) -> (4,4) -> 40004!
        expectString(result, "2010202,40004,5")
        #if arch(arm64) && os(macOS)
            #expect(context.interpreter.jitTelemetry.tier2CompiledFunctions >= 1)
            #expect(context.interpreter.jitTelemetry.tier2DeoptimizedFunctions >= 1)
        #endif
    }

    // MARK: - 8. Recursion, Switch & StepCheck Budget Cancellation

    @Test("Tier-2 executes direct recursive calls and dense integer switches accurately")
    func recursionAndSwitch() throws {
        let context = makeTier2Context()
        defer { context.invalidate() }

        let result = try context.evaluate(
            """
            function fib(n) {
                return n < 2 ? n : fib(n - 1) + fib(n - 2);
            }
            const f17 = fib(17);

            function switchLoop(n) {
                let sum = 0;
                for (let i = 0; i < n; i++) {
                    switch (i & 7) {
                    case 0: sum += 1; break;
                    case 1: sum += 2; break;
                    case 2: sum += 3;
                    case 3: sum += 4; break;
                    case 4: sum -= 1; break;
                    default: sum += (i & 3);
                    }
                }
                return sum;
            }
            let sw = 0;
            for (let k = 0; k < 25; k++) sw = switchLoop(800);
            [f17, sw].join(",");
            """
        )
        // fib(17) = 1597
        // switchLoop(8): 0->+1, 1->+2, 2->+3+4=7, 3->+4, 4->-1, 5->+1, 6->+2, 7->+3 => 19 per 8 iters; 100*19 = 1900
        expectString(result, "1597,1900")
    }

    @Test("Tier-2 stepCheck enforces execution step budget and cancels hot loops cleanly")
    func stepCheckBudgetCancellation() throws {
        // First warm up and compile the loop under a generous budget, then run with a tiny budget.
        let context = makeTier2Context(maximumSteps: 50_000_000)
        defer { context.invalidate() }

        _ = try context.evaluate(
            """
            function spin(n) {
                let s = 0;
                for (let i = 0; i < n; i++) s = (s + i) | 0;
                return s;
            }
            for (let k = 0; k < 25; k++) spin(2000);
            """
        )
        #if arch(arm64) && os(macOS)
            #expect(context.interpreter.jitTelemetry.tier2CompiledFunctions >= 1)
        #endif

        // Lower stepsRemaining and verify stepCheck cancels a long Tier-2 loop with budgetExceeded.
        let tinyContext = JSContext(limits: JSExecutionLimits(maximumSteps: 50_000, jitMode: .tier2))
        defer { tinyContext.invalidate() }
        var threwBudget = false
        do {
            _ = try tinyContext.evaluate(
                """
                function runForever() {
                    let s = 0;
                    for (let i = 0; i < 10000000; i++) s = (s + i) | 0;
                    return s;
                }
                for (let k = 0; k < 5; k++) runForever();
                """
            )
        } catch let error as JSError {
            if case .budgetExceeded = error {
                threwBudget = true
            }
        }
        #expect(threwBudget, "expected JSError.budgetExceeded from Tier-2 stepCheck")
    }

    // MARK: - 9. Phase T2-D: Inline remI32, Math Intrinsics, OSR, Prototype ICs & String Indexing

    @Test("Tier-2 inline remI32 handles constants, negative dividends, and -0.0/zero deopts")
    func inlineRemI32AndEdgeDeopts() throws {
        let context = makeTier2Context()
        defer { context.invalidate() }

        let result = try context.evaluate(
            """
            function remConst(n) {
                let acc = 0;
                for (let i = 0; i < n; i++) {
                    acc += (i % 3) + (i % 5) + (i % 8) + (i % 1009);
                }
                return acc;
            }
            function remDyn(a, b, n) {
                let last = 0;
                for (let i = 0; i < n; i++) {
                    last = (a + i) % b;
                }
                return last;
            }
            let c = 0;
            let d = 0;
            for (let k = 0; k < 25; k++) {
                c = remConst(600);
                d = remDyn(10, 7, 200);
            }
            // Verify negative non-zero remainder, -0.0 deopt, divisor 0 -> NaN, INT32_MIN % -1 -> -0.0
            const negRem = remDyn(-7, 3, 1);
            const negZero = remDyn(-6, 3, 1);
            const divZero = remDyn(5, 0, 1);
            const minNegOne = remDyn(-2147483648, -1, 1);
            [
                c,
                d,
                negRem,
                Object.is(negZero, -0),
                Number.isNaN(divZero),
                Object.is(minNegOne, -0)
            ].join(",");
            """
        )
        // remConst(600):
        // sum(i%3, 0..599) = 200*(0+1+2) = 600
        // sum(i%5, 0..599) = 120*(0+1+2+3+4) = 1200
        // sum(i%8, 0..599) = 75*(0..7=28) = 2100
        // sum(i%1009, 0..599) = 599*600/2 = 179700
        // total = 183600; remDyn(10, 7, 200): (10+199)%7 = 209%7 = 6
        expectString(result, "183600,6,-1,true,true,true")
        #if arch(arm64) && os(macOS)
            #expect(context.interpreter.jitTelemetry.tier2CompiledFunctions >= 2)
            #expect(context.interpreter.jitTelemetry.tier2DeoptimizedFunctions >= 1)
        #endif
    }

    @Test("Tier-2 lowers Math.* intrinsics (1/2/3 args, -0.0/NaN) and deopts when Math is patched")
    func mathIntrinsicsAndMonkeyPatchDeopt() throws {
        let context = makeTier2Context()
        defer { context.invalidate() }

        let result = try context.evaluate(
            """
            function mathLoop(n) {
                let acc = 0;
                for (let i = 1; i <= n; i++) {
                    const f = i * 0.5;
                    acc += Math.floor(f) + Math.ceil(f) + Math.trunc(f) + Math.round(f)
                        + Math.abs(-i) + Math.sign(50 - i) + Math.clz32(i) + Math.imul(i, 3)
                        + Math.min(i, 40, 25) + Math.max(i, 10, 20) + Math.sqrt(i * i);
                }
                return acc;
            }
            function minMaxEdge(a, b) {
                let r1 = 0, r2 = 0;
                for (let i = 0; i < 400; i++) {
                    r1 = Math.min(a, b);
                    r2 = Math.max(a, b);
                }
                return [Object.is(r1, -0), Object.is(r2, +0), Number.isNaN(r1), Number.isNaN(r2)].join(":");
            }
            let warm = 0;
            for (let k = 0; k < 25; k++) {
                warm = mathLoop(120);
                minMaxEdge(-0, +0);
            }
            const signedZero = minMaxEdge(-0, +0);
            const nanEdge = minMaxEdge(NaN, 1);

            const origSqrt = Math.sqrt;
            Math.sqrt = function(x) { return x + 1; };
            const patched = mathLoop(2);
            Math.sqrt = origSqrt;
            [warm, signedZero, nanEdge, patched].join("|");
            """
        )
        // Compare against independent JS calculation with Math.sqrt patched for n=2:
        // i=1: f=0.5 -> floor=0, ceil=1, trunc=0, round=1, abs=1, sign=1, clz32=31, imul=3, min=1, max=20, sqrt(1)->2 => 61
        // i=2: f=1.0 -> floor=1, ceil=1, trunc=1, round=1, abs=2, sign=1, clz32=30, imul=6, min=2, max=20, sqrt(4)->5 => 70
        // patched = 131
        let expectedWarm = try JSContext(limits: JSExecutionLimits(jitMode: .off)).evaluate(
            """
            let acc = 0;
            for (let i = 1; i <= 120; i++) {
                const f = i * 0.5;
                acc += Math.floor(f) + Math.ceil(f) + Math.trunc(f) + Math.round(f)
                    + Math.abs(-i) + Math.sign(50 - i) + Math.clz32(i) + Math.imul(i, 3)
                    + Math.min(i, 40, 25) + Math.max(i, 10, 20) + Math.sqrt(i * i);
            }
            String(acc);
            """
        )
        guard case .string(let expectedStr) = expectedWarm else {
            Issue.record("expected reference string")
            return
        }
        expectString(result, "\(expectedStr.text)|true:true:false:false|false:false:true:true|131")
        #if arch(arm64) && os(macOS)
            #expect(context.interpreter.jitTelemetry.tier2CompiledFunctions >= 2)
            #expect(context.interpreter.jitTelemetry.tier2DeoptimizedFunctions >= 1)
        #endif
    }

    @Test("Tier-2 Loop OSR enters single-call hot loops mid-execution with exact result")
    func loopOSREntry() throws {
        let context = makeTier2Context()
        defer { context.invalidate() }

        let result = try context.evaluate(
            """
            const sumPart = (function() {
                let sum = 0;
                for (let i = 0; i < 20000; i++) {
                    sum = (sum + ((i * 3) ^ (i >>> 1))) | 0;
                }
                return sum;
            })();
            const pushPart = (function() {
                const out = [];
                for (let i = 0; i < 40; i++) {
                    let inner = 0;
                    for (let j = 0; j < 40; j++) {
                        inner += i + j;
                    }
                    out.push(inner);
                }
                return out.length + ":" + out[4] + ":" + out[39];
            })();
            sumPart + ":" + pushPart;
            """
        )
        let ref = try JSContext(limits: JSExecutionLimits(jitMode: .off)).evaluate(
            """
            const sumPart = (function() {
                let sum = 0;
                for (let i = 0; i < 20000; i++) {
                    sum = (sum + ((i * 3) ^ (i >>> 1))) | 0;
                }
                return sum;
            })();
            const pushPart = (function() {
                const out = [];
                for (let i = 0; i < 40; i++) {
                    let inner = 0;
                    for (let j = 0; j < 40; j++) {
                        inner += i + j;
                    }
                    out.push(inner);
                }
                return out.length + ":" + out[4] + ":" + out[39];
            })();
            sumPart + ":" + pushPart;
            """
        )
        guard case .string(let expected) = ref else {
            Issue.record("expected reference string")
            return
        }
        expectString(result, expected.text)
        #if arch(arm64) && os(macOS)
            #expect(context.interpreter.jitTelemetry.tier2CompiledFunctions >= 1)
        #endif
    }

    @Test("Tier-2 specializes prototype getters, setters, absent properties and deopts on prototype mutation")
    func prototypeAccessorsAbsentAndMutationDeopt() throws {
        let context = makeTier2Context()
        defer { context.invalidate() }

        let result = try context.evaluate(
            """
            const proto = {
                get doubled() { return this.x * 2; },
                set doubled(v) { this.x = v >> 1; }
            };
            function runAccessors(obj, empty, n) {
                let sum = 0;
                for (let i = 0; i < n; i++) {
                    obj.doubled = i;
                    sum += obj.doubled + (empty.missing ?? 3);
                }
                return sum;
            }
            const item = Object.create(proto);
            item.x = 0;
            const bare = {};
            let warm = 0;
            for (let k = 0; k < 25; k++) {
                warm = runAccessors(item, bare, 400);
            }
            // Mutate prototype: redefine getter and add previously-absent property on Object.prototype.
            Object.defineProperty(proto, "doubled", {
                get() { return this.x * 3; },
                set(v) { this.x = v >> 1; },
                configurable: true
            });
            bare.missing = 10;
            const afterMutation = runAccessors(item, bare, 4);
            [warm, afterMutation].join(",");
            """
        )
        // warm: sum_{i=0..399} (((i >> 1) * 2) + 3) = 2 * sum(0,0,1,1,...,199,199) + 1200
        //     = 4 * (199*200/2) + 1200 = 79600 + 1200 = 80800
        // afterMutation (n=4): i=0->0+10=10, i=1->0+10=10, i=2->3+10=13, i=3->3+10=13 => 46
        expectString(result, "80800,46")
        #if arch(arm64) && os(macOS)
            #expect(context.interpreter.jitTelemetry.tier2CompiledFunctions >= 1)
            #expect(context.interpreter.jitTelemetry.tier2InlinedCalls >= 2)
            #expect(context.interpreter.jitTelemetry.tier2DeoptimizedFunctions >= 1)
        #endif
    }

    @Test("Tier-2 fast ASCII charCodeAt and s[i] indexing handle narrow, packed, and non-ASCII strings")
    func stringCharCodeAndIndexingFastPath() throws {
        let context = makeTier2Context()
        defer { context.invalidate() }

        let result = try context.evaluate(
            """
            function scanString(s) {
                let codeSum = 0;
                let spaces = 0;
                let nonSpaces = 0;
                for (let i = 0; i < s.length; i++) {
                    codeSum += s.charCodeAt(i);
                    const ch = s[i];
                    if (ch === " ") spaces++;
                    else if (ch !== "!") nonSpaces++;
                }
                return codeSum + ":" + spaces + ":" + nonSpaces;
            }
            const narrow = "the quick brown fox jumps over the lazy dog! ".repeat(8);
            const packed = "a b!c";
            const shortWide = "α β!γ";
            const longWide = "α β!γ ".repeat(8);
            let rNarrow = "";
            for (let k = 0; k < 25; k++) {
                rNarrow = scanString(narrow);
            }
            const rPacked = scanString(packed);
            const rShortWide = scanString(shortWide);
            const rLongWide = scanString(longWide);
            const rEmpty = scanString("");
            [rNarrow, rPacked, rShortWide, rLongWide, rEmpty].join("|");
            """
        )
        let ref = try JSContext(limits: JSExecutionLimits(jitMode: .off)).evaluate(
            """
            function scanString(s) {
                let codeSum = 0;
                let spaces = 0;
                let nonSpaces = 0;
                for (let i = 0; i < s.length; i++) {
                    codeSum += s.charCodeAt(i);
                    const ch = s[i];
                    if (ch === " ") spaces++;
                    else if (ch !== "!") nonSpaces++;
                }
                return codeSum + ":" + spaces + ":" + nonSpaces;
            }
            const narrow = "the quick brown fox jumps over the lazy dog! ".repeat(8);
            const longWide = "α β!γ ".repeat(8);
            [scanString(narrow), scanString("a b!c"), scanString("α β!γ"), scanString(longWide), scanString("")].join("|");
            """
        )
        guard case .string(let expected) = ref else {
            Issue.record("expected reference string")
            return
        }
        expectString(result, expected.text)
        #if arch(arm64) && os(macOS)
            #expect(context.interpreter.jitTelemetry.tier2CompiledFunctions >= 1)
        #endif
    }

    @Test(
        "Tier-2 scalar-replaces N-element swaps, rest patterns, and array-element swaps with iterator deopt"
    )
    func multiElementDestructuringAndRestExecution() throws {
        let context = makeTier2Context()
        defer { context.invalidate() }

        let result = try context.evaluate(
            """
            function runDestructure(n) {
                let a = 1, b = 2, c = 3, sum = 0;
                const pair = [10, 20];
                for (let i = 0; i < n; i++) {
                    [a, b, c] = [b, c, (a + 1) & 255];
                    const [x, , ...rest] = [a, b, c, i];
                    sum += x + rest.length;
                    const p = i & 1, q = p ^ 1;
                    [pair[p], pair[q]] = [pair[q], pair[p]];
                    sum += pair[p];
                }
                return sum + a + b + c;
            }
            let warm = 0;
            for (let k = 0; k < 25; k++) warm = runDestructure(80);
            const origIter = Array.prototype[Symbol.iterator];
            Array.prototype[Symbol.iterator] = function* () { yield 7; yield 8; yield 9; yield 10; };
            let mutated = 0;
            try {
                mutated = runDestructure(2);
            } finally {
                Array.prototype[Symbol.iterator] = origIter;
            }
            warm + "," + mutated;
            """
        )
        let ref = try JSContext(limits: JSExecutionLimits(jitMode: .off)).evaluate(
            """
            function runDestructure(n) {
                let a = 1, b = 2, c = 3, sum = 0;
                const pair = [10, 20];
                for (let i = 0; i < n; i++) {
                    [a, b, c] = [b, c, (a + 1) & 255];
                    const [x, , ...rest] = [a, b, c, i];
                    sum += x + rest.length;
                    const p = i & 1, q = p ^ 1;
                    [pair[p], pair[q]] = [pair[q], pair[p]];
                    sum += pair[p];
                }
                return sum + a + b + c;
            }
            const warm = runDestructure(80);
            const origIter = Array.prototype[Symbol.iterator];
            Array.prototype[Symbol.iterator] = function* () { yield 7; yield 8; yield 9; yield 10; };
            let mutated = 0;
            try {
                mutated = runDestructure(2);
            } finally {
                Array.prototype[Symbol.iterator] = origIter;
            }
            warm + "," + mutated;
            """
        )
        guard case .string(let expected) = ref else {
            Issue.record("expected reference string")
            return
        }
        expectString(result, expected.text)
        #if arch(arm64) && os(macOS)
            #expect(context.interpreter.jitTelemetry.tier2CompiledFunctions >= 1)
            #expect(context.interpreter.jitTelemetry.tier2DeoptimizedFunctions >= 1)
        #endif
    }

    @Test(
        "Tier-2 handles polymorphic reads, shared-shape subclass methods, super methods, and deopts on mutation"
    )
    func polymorphicReadsMethodsAndSuperExecution() throws {
        let context = makeTier2Context()
        defer { context.invalidate() }

        let script = """
            class Base {
                constructor(n) { this.n = n; }
                score() { return this.n + 1; }
                metric() { return this.n * 2; }
            }
            class Alpha extends Base {
                score() { return super.score() + this.n * 2; }
                metric() { return this.n * this.n; }
            }
            class Beta extends Base {
                metric() { return 3 * this.n; }
            }
            function polyReads(list) {
                let s = 0;
                for (let i = 0; i < list.length; i++) s += list[i].v + list[i].k;
                return s;
            }
            function polyMethods(items) {
                let s = 0;
                for (let r = 0; r < 4; r++) {
                    for (const item of items) s += item.metric();
                }
                return s;
            }
            function superLoop(obj, n) {
                let s = 0;
                for (let i = 0; i < n; i++) s += obj.score();
                return s;
            }
            const objs = [];
            for (let i = 0; i < 30; i++) {
                objs.push(i % 3 === 0 ? { v: i, k: 1 } : i % 3 === 1 ? { k: 2, v: i } : { z: 0, k: 3, v: i });
            }
            const subs = [];
            for (let i = 0; i < 20; i++) subs.push((i & 1) ? new Alpha(i) : new Beta(i));
            const aObj = new Alpha(4);
            let r1 = 0, r2 = 0, r3 = 0;
            for (let k = 0; k < 25; k++) {
                r1 = polyReads(objs);
                r2 = polyMethods(subs);
                r3 = superLoop(aObj, 60);
            }
            // Mutate inputs & prototype to exercise deopt paths cleanly.
            objs.push({ q: 9, w: 8, k: 4, v: 5 });
            const r1After = polyReads(objs);
            Base.prototype.score = function () { return this.n + 10; };
            const r3After = superLoop(aObj, 3);
            [r1, r2, r3, r1After, r3After].join(",");
            """
        let result = try context.evaluate(script)
        let ref = try JSContext(limits: JSExecutionLimits(jitMode: .off)).evaluate(script)
        guard case .string(let expected) = ref else {
            Issue.record("expected reference string")
            return
        }
        expectString(result, expected.text)
        #if arch(arm64) && os(macOS)
            #expect(context.interpreter.jitTelemetry.tier2CompiledFunctions >= 3)
            #expect(context.interpreter.jitTelemetry.tier2InlinedCalls >= 3)
            #expect(context.interpreter.jitTelemetry.tier2DeoptimizedFunctions >= 1)
        #endif
    }

    @Test(
        "Tier-2 accelerates pure self-recursion, closure writes, array push/pop, wrapping i32, and eval loops"
    )
    func recursionClosuresArrayPushPopWrappingAndEval() throws {
        let context = makeTier2Context()
        defer { context.invalidate() }

        let script = """
            function fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }
            function makeAdder(step) {
                let acc = 0;
                return () => (acc += step);
            }
            function runClosuresAndPushPop(n) {
                const buf = [];
                for (let i = 0; i < n; i++) buf.push({ a: i, b: i & 7 });
                let total = 0;
                for (let i = 0; i < 40; i++) {
                    const inc = makeAdder(i & 3);
                    for (let j = 0; j < 6; j++) total += inc();
                }
                while (buf.length > 0) {
                    const item = buf.pop();
                    total = (total * 31 + item.a + item.b) | 0;
                }
                return total;
            }
            let fVal = 0, cVal = 0;
            for (let k = 0; k < 20; k++) {
                fVal = fib(14);
                cVal = runClosuresAndPushPop(30);
            }
            const evalVal = (0, eval)(
                "var t = 0; for (let i = 0; i < 600; i++) { t = ((t * 31 + i) ^ (i >>> 1)) | 0; } t;"
            );
            // Verify Array.prototype.push override triggers clean deopt.
            const origPush = Array.prototype.push;
            let pushHits = 0;
            Array.prototype.push = function (v) { pushHits++; return origPush.call(this, v); };
            let afterPush = 0;
            try {
                afterPush = runClosuresAndPushPop(4);
            } finally {
                Array.prototype.push = origPush;
            }
            [fVal, cVal, evalVal, afterPush, pushHits].join(",");
            """
        let result = try context.evaluate(script)
        let ref = try JSContext(limits: JSExecutionLimits(jitMode: .off)).evaluate(script)
        guard case .string(let expected) = ref else {
            Issue.record("expected reference string")
            return
        }
        expectString(result, expected.text)
        #if arch(arm64) && os(macOS)
            #expect(context.interpreter.jitTelemetry.tier2CompiledFunctions >= 2)
            #expect(context.interpreter.jitTelemetry.tier2DeoptimizedFunctions >= 1)
        #endif
    }

    @Test(
        "Tier-2 accelerates call/apply/bind, tagged templates, arguments/rest/spread, and destructured defaults with deopt fidelity"
    )
    func callApplyBindTemplatesArgumentsAndDefaults() throws {
        let context = makeTier2Context()
        defer { context.invalidate() }

        let script = """
            "use strict";
            function compute(a, b) { return this.k + a * b; }
            const holder = { k: 5 };
            const bound = compute.bind(holder, 3);
            function runCallApplyBind(n) {
                let s = 0;
                for (let i = 0; i < n; i++) {
                    s += compute.call(holder, i, 2) + compute.apply(holder, [i, 4]) + bound(i);
                }
                return s;
            }

            function tag(parts, ...vals) { return parts.raw.length + parts[0].length + vals[0]; }
            function runTemplates(list) {
                let s = 0;
                for (let i = 0; i < 400; i++) {
                    const v = list[i % list.length] | 0;
                    s += tag`p=${v}:${99}` + `v=${v}:${v - 1}`.length;
                }
                return s;
            }

            function sumArgs() {
                let s = 0;
                for (let i = 0; i < arguments.length; i++) s += arguments[i];
                return s;
            }
            const headAndRest = (first, ...rest) => first + rest.length + rest[0];
            function runSpreadAndArgs(arr, n) {
                let s = 0;
                for (let i = 0; i < n; i++) {
                    s += sumArgs(i, 2, 3) + headAndRest(i, 7, 8) + sumArgs(...arr, i)
                        + Math.max(...arr) + Math.min(...arr);
                }
                return s;
            }

            function withDefaults({ a = 1, b: { c = 2 } = {} } = {}, [x, , y = 4] = [3, 5], m = a + x) {
                return a + c + x + y + m;
            }
            function runDefaults(n) {
                let s = 0;
                for (let i = 0; i < n; i++) {
                    s += withDefaults() + withDefaults({ a: i }) + withDefaults({ b: { c: i } }, [i, 0, 2]);
                }
                return s;
            }

            let out = [];
            for (let r = 0; r < 12; r++) {
                out = [
                    runCallApplyBind(200),
                    runTemplates([0, -1, 42, -9999, 100000]),
                    runSpreadAndArgs([1, 2, 3, 4], 100),
                    runDefaults(100),
                ];
            }

            // Edge cases & monkey-patch deopts (including Int32.min - 1 overflow in template)
            const edgeMax = [
                runTemplates([-2147483648, 0, -1]),
                Math.max(...[]),
                Math.min(...[]),
                runSpreadAndArgs([-0, 0, NaN], 2),
                runSpreadAndArgs([1, "2", 3], 2),
            ];

            const origCall = Function.prototype.call;
            let callIntercepts = 0;
            Function.prototype.call = function (...args) {
                callIntercepts++;
                return origCall.apply(this, args);
            };
            let afterCallPatch = 0;
            try {
                afterCallPatch = runCallApplyBind(3);
            } finally {
                Function.prototype.call = origCall;
            }

            const origIter = Array.prototype[Symbol.iterator];
            let iterIntercepts = 0;
            Array.prototype[Symbol.iterator] = function () {
                iterIntercepts++;
                return origIter.call(this);
            };
            let afterIterPatch = 0;
            try {
                afterIterPatch = runSpreadAndArgs([2, 4], 2);
            } finally {
                Array.prototype[Symbol.iterator] = origIter;
            }

            [...out, ...edgeMax, afterCallPatch, callIntercepts, afterIterPatch, iterIntercepts].join(",");
            """
        let result = try context.evaluate(script)
        let ref = try JSContext(limits: JSExecutionLimits(jitMode: .off)).evaluate(script)
        guard case .string(let expected) = ref else {
            Issue.record("expected reference string")
            return
        }
        expectString(result, expected.text)
        #if arch(arm64) && os(macOS)
            #expect(context.interpreter.jitTelemetry.tier2CompiledFunctions >= 4)
            #expect(context.interpreter.jitTelemetry.tier2DeoptimizedFunctions >= 2)
        #endif
    }

    @Test(
        "Tier-2 handles derived constructors, private fields, GC shape retention, and transactional closure-factory overflow deopts"
    )
    func derivedConstructorsPrivateFieldsPrototypesAndClosureFactories() throws {
        let context = makeTier2Context()
        defer { context.invalidate() }

        let script = """
            "use strict";
            class Base {
                tag = "b";
                constructor(v) { this.v = v; }
                get doubled() { return this.v * 2; }
            }
            class Derived extends Base {
                constructor(v) { super(v); this.tag = "d"; }
            }
            class Forwarded extends Base {}

            function runDerived(n) {
                let s = 0;
                for (let i = 0; i < n; i++) {
                    const d = new Derived(i);
                    const f = new Forwarded(i);
                    s += d.v + f.doubled + (d instanceof Base ? 1 : 0);
                }
                return s;
            }

            function runLocalPrototypeChain(n) {
                function Parent(x) { this.x = x; }
                Parent.prototype.read = function () { return this.x; };
                function Child(x) { Parent.call(this, x); }
                Child.prototype = Object.create(Parent.prototype, { constructor: { value: Child } });
                let s = 0;
                for (let i = 0; i < n; i++) {
                    const c = new Child(i);
                    s += c.read() + (c instanceof Parent ? 1 : 0);
                }
                return s;
            }

            function runPrivateClass(n) {
                class Counter {
                    #sum = 0;
                    static #created = 0;
                    constructor() { Counter.#created++; }
                    #accept(x) { return x >= 0; }
                    add(x) { if (this.#accept(x)) this.#sum += x; return this; }
                    get value() { return this.#sum; }
                    static has(o) { return #sum in o; }
                }
                const c = new Counter();
                let seen = 0;
                for (let i = 0; i < n; i++) {
                    c.add(i);
                    if (Counter.has(c)) seen++;
                }
                return c.value + seen;
            }

            function makeStepper(delta) {
                let cur = 0;
                return () => (cur += delta);
            }
            function runClosureFactory(outerN, stepOverride) {
                let total = 0;
                for (let i = 0; i < outerN; i++) {
                    const step = stepOverride !== 0 ? stepOverride : (i & 3);
                    const next = makeStepper(step);
                    for (let j = 0; j < 8; j++) total += next();
                }
                return total;
            }

            let derivedRes = 0, protoRes = 0, privRes = 0, closureRes = 0;
            for (let r = 0; r < 30; r++) {
                derivedRes = runDerived(40);
                protoRes = runLocalPrototypeChain(40);
                privRes = runPrivateClass(50);
                closureRes = runClosureFactory(30, 0);
            }

            // Trigger an Int32 overflow mid-inner-loop inside a scalar-replaced closure factory
            // to verify exact transactional rollback to pre-call state.
            const closureOverflow = runClosureFactory(3, 0x30000000);

            // Verify custom Symbol.hasInstance deopts cleanly on `protoInstanceOf`.
            let customHasInstanceCalls = 0;
            Object.defineProperty(Base, Symbol.hasInstance, {
                configurable: true,
                value() { customHasInstanceCalls++; return false; },
            });
            let afterHasInstance = 0;
            try {
                afterHasInstance = runDerived(3);
            } finally {
                delete Base[Symbol.hasInstance];
            }

            // 6. Store object/tagged values into a dense array loaded from an object slot
            //    (promotes the array reference to a borrowed object pointer in Tier-2).
            function writeBorrowedArray(holder, items) {
                let sum = 0;
                for (let i = 0; i < 64; i++) {
                    const obj = items[i & 3];
                    holder.buf[i] = obj;
                    sum += holder.buf[i].v;
                }
                return sum;
            }
            const holder = { buf: new Array(64).fill(null) };
            const items = [{ v: 1 }, { v: 2 }, { v: 3 }, { v: 4 }];
            let borrowedArrRes = 0;
            for (let k = 0; k < 25; k++) borrowedArrRes = writeBorrowedArray(holder, items);

            [
                derivedRes,
                protoRes,
                privRes,
                closureRes,
                closureOverflow,
                afterHasInstance,
                customHasInstanceCalls,
                borrowedArrRes,
            ].join(",");
            """
        let result = try context.evaluate(script)
        // Exercise GC shape pruning mid-session and re-run `runLocalPrototypeChain` + `runPrivateClass`.
        _ = context.collectCycles()
        let postGC = try context.evaluate("runLocalPrototypeChain(40) + ',' + runPrivateClass(50)")

        let refCtx = JSContext(limits: JSExecutionLimits(jitMode: .off))
        defer { refCtx.invalidate() }
        let ref = try refCtx.evaluate(script)
        let refPostGC = try refCtx.evaluate("runLocalPrototypeChain(40) + ',' + runPrivateClass(50)")
        guard case .string(let expected) = ref, case .string(let expectedPostGC) = refPostGC else {
            Issue.record("expected reference strings")
            return
        }
        expectString(result, expected.text)
        expectString(postGC, expectedPostGC.text)
        #if arch(arm64) && os(macOS)
            #expect(context.interpreter.jitTelemetry.tier2CompiledFunctions >= 4)
            #expect(context.interpreter.jitTelemetry.tier2DeoptimizedFunctions >= 2)
        #endif
    }

    @Test("Tier-2 compiles try/finally and try/catch happy paths and deopts cleanly on throw")
    func tryCatchAndFinallyHappyPathAndThrowDeopt() throws {
        let context = makeTier2Context()
        defer { context.invalidate() }

        let script = """
            // 1. Hot try/finally loop (zero-cost happy path)
            function tryFinallyLoop(n) {
                let sum = 0;
                for (let i = 0; i < n; i++) {
                    try {
                        sum += i & 15;
                    } finally {
                        sum -= 1;
                    }
                }
                return sum;
            }

            // 2. try/catch inside loop with live variable read only by catch + late throw
            function tryCatchLateThrow(n, boomAt) {
                let sum = 0;
                for (let i = 0; i < n; i++) {
                    let snapshot = i * 3 + 7;
                    try {
                        sum += i & 7;
                        if (i === boomAt) throw snapshot + 100;
                        sum += 1;
                    } catch (e) {
                        sum += e + snapshot;
                    }
                }
                return sum;
            }

            // 3. return and break through finally
            function returnAndBreakThroughFinally(n, stopAt, retAt) {
                let acc = 0;
                let finRuns = 0;
                for (let i = 0; i < n; i++) {
                    try {
                        acc += i;
                        if (i === retAt) return acc * 10 + finRuns;
                        if (i === stopAt) break;
                    } finally {
                        finRuns += 1;
                        acc += 2;
                    }
                }
                return acc * 100 + finRuns;
            }

            // 4. Nested try/finally: happy path + inner throw
            function nestedTryFinally(n, boomAt) {
                let total = 0;
                let log = 0;
                for (let i = 0; i < n; i++) {
                    try {
                        try {
                            total += i;
                            if (i === boomAt) throw 17;
                        } finally {
                            log = log * 3 + 1;
                            total += 1;
                        }
                    } catch (e) {
                        total += e;
                    } finally {
                        log = log * 3 + 2;
                        total += 2;
                    }
                }
                return total + ":" + (log & 0xffff);
            }

            // 5. Exception inside an inlined helper called inside try/catch (non-final & final)
            function readVal(obj) {
                return obj.v + 1;
            }
            function tryInlinedHelper(list) {
                let sum = 0;
                for (let i = 0; i < list.length; i++) {
                    let before = i * 2 + 5;
                    try {
                        sum += readVal(list[i]);
                    } catch (e) {
                        sum += before + (e instanceof TypeError ? 1000 : -1);
                    }
                }
                return sum;
            }
            function tryFinalCallHelper(list) {
                let sum = 0;
                for (let i = 0; i < list.length; i++) {
                    try {
                        sum = readVal(list[i]);
                    } catch (e) {
                        sum = -99 - i;
                    }
                }
                return sum;
            }

            // 6. Hot loop inside finally after an exception entered finally
            function hotLoopInFinallyAfterThrow(n, shouldThrow) {
                let finSum = 0;
                try {
                    if (shouldThrow) throw 42;
                    finSum = 1;
                } finally {
                    for (let i = 0; i < n; i++) finSum += i & 7;
                }
                return finSum;
            }

            let r1 = 0, r2 = 0, r3a = 0, r3b = 0, r3c = 0, r4a = "";
            const goodList = [];
            for (let i = 0; i < 64; i++) goodList.push({ v: i });
            let r5a = 0, r5c = 0;

            for (let k = 0; k < 25; k++) {
                r1 = tryFinallyLoop(200);
                r2 = tryCatchLateThrow(120, -1);
                r3a = returnAndBreakThroughFinally(80, -1, -1);
                r3b = returnAndBreakThroughFinally(80, 30, -1);
                r3c = returnAndBreakThroughFinally(80, -1, 25);
                r4a = nestedTryFinally(80, -1);
                r5a = tryInlinedHelper(goodList);
                r5c = tryFinalCallHelper(goodList);
            }

            // Now trigger throws after Tier-2 compilation!
            const r2Throw = tryCatchLateThrow(120, 55);
            const r4Throw = nestedTryFinally(80, 40);
            const badList = goodList.slice();
            badList[30] = null;
            const r5Throw = tryInlinedHelper(badList);
            const r5FinalThrow = tryFinalCallHelper(badList);

            // Warm hotLoopInFinallyAfterThrow and verify rethrow after hot finally loop
            let r6Normal = 0;
            for (let k = 0; k < 20; k++) r6Normal = hotLoopInFinallyAfterThrow(150, false);
            let r6Caught = -1;
            try {
                hotLoopInFinallyAfterThrow(400, true);
            } catch (e) {
                r6Caught = e;
            }

            [
                r1, r2, r2Throw,
                r3a, r3b, r3c,
                r4a, r4Throw,
                r5a, r5Throw, r5c, r5FinalThrow,
                r6Normal, r6Caught,
            ].join("|");
            """
        let result = try context.evaluate(script)
        let refCtx = JSContext(limits: JSExecutionLimits(jitMode: .off))
        defer { refCtx.invalidate() }
        let ref = try refCtx.evaluate(script)
        guard case .string(let expected) = ref else {
            Issue.record("expected reference string")
            return
        }
        expectString(result, expected.text)
        #if arch(arm64) && os(macOS)
            #expect(context.interpreter.jitTelemetry.tier2CompiledFunctions >= 4)
            #expect(context.interpreter.jitTelemetry.tier2DeoptimizedFunctions >= 2)
        #endif
    }

    @Test(
        "Tier-2 slot-promotion writeback on deopt, tuple for-of cache invalidation, string elem deopts, local class inlining, and loop captures"
    )
    func tier2SlotPromotionTupleIterStringElemAndLocalClassExecution() throws {
        let context = JSContext(limits: JSExecutionLimits(jitMode: .tier2))
        defer { context.invalidate() }

        let script = """
            // 1. Loop-carried object slot promotion: normal exit, early break, early return, and
            //    mid-loop Int32 overflow deopt must flush every promoted slot faithfully.
            function mutateBox(box, n, step, breakAt, returnAt) {
                for (let i = 0; i < n; i++) {
                    box.a = i;
                    box.b += step;
                    box.c = box.b & 1023;
                    if (i === breakAt) break;
                    if (i === returnAt) return box.a + box.b + box.c;
                }
                return box.a + box.b + box.c;
            }
            let r1Warm = 0;
            for (let k = 0; k < 25; k++) {
                const bx = { a: 0, b: 0, c: 0 };
                r1Warm = mutateBox(bx, 120, 3, -1, -1);
            }
            const bxBreak = { a: 0, b: 0, c: 0 };
            const r1Break = mutateBox(bxBreak, 120, 5, 40, -1);
            const bxRet = { a: 0, b: 0, c: 0 };
            const r1Ret = mutateBox(bxRet, 120, 7, -1, 35);
            // Trigger mid-loop Int32 overflow inside `box.b += step` to verify cold deopt writebacks!
            const bxOverflow = { a: 0, b: 2147483640, c: 0 };
            const r1Overflow = mutateBox(bxOverflow, 20, 5, -1, -1);

            // 2. Nested constant tuple for-of with loop side effects + prototype `.return` invalidation.
            function walkGrid(out, stopAt) {
                let s = 0;
                for (let step = 0; step < 30; step++) {
                    const x = step % 5, y = (step / 5) | 0;
                    for (const [dx, dy] of [[1, 0], [-1, 0], [0, 1], [0, -1]]) {
                        const nx = x + dx, ny = y + dy;
                        if (nx < 0 || ny < 0 || nx >= 5 || ny >= 5) continue;
                        const idx = ny * 5 + nx;
                        out[idx] = (out[idx] || 0) + 1;
                        s += idx;
                        if (step === stopAt) break;
                    }
                }
                return s + out[12];
            }
            let r2Warm = 0;
            for (let k = 0; k < 25; k++) r2Warm = walkGrid(new Array(25).fill(0), -1);
            let protoReturnHits = 0;
            Object.prototype.return = function () {
                protoReturnHits++;
                return { done: true, value: undefined };
            };
            const r2ProtoBreak = walkGrid(new Array(25).fill(0), 5);
            delete Object.prototype.return;

            // 3. Local class re-created per invocation with inlined `.push`/`.pop` methods.
            function runLocalStack(limit) {
                class Stack {
                    items = [];
                    pushVal(v) {
                        const a = this.items;
                        a.push({ v: v, d: v * 2 });
                        return a.length;
                    }
                    popVal() {
                        const a = this.items;
                        const top = a.pop();
                        return top ? top.v + top.d : 0;
                    }
                }
                const st = new Stack();
                let acc = 0;
                for (let i = 0; i < limit; i++) {
                    st.pushVal(i);
                    if ((i & 1) === 1) acc += st.popVal();
                }
                while (st.items.length) acc += st.popVal();
                return acc;
            }
            let r3 = 0;
            for (let k = 0; k < 30; k++) r3 = runLocalStack(40);

            // 4. String-keyed computed property reads & writes + deopt on non-writable, accessor, proto, Symbol.
            function tally(target, keys, n) {
                let sum = 0;
                for (let i = 0; i < n; i++) {
                    const k = keys[i % keys.length];
                    target[k] = (target[k] || 0) + i;
                    sum += target[k];
                }
                return sum;
            }
            let r4Warm = 0;
            const stdKeys = ["a", "bb", "aLongComputedPropertyKey"];
            for (let k = 0; k < 25; k++) r4Warm = tally({}, stdKeys, 80);
            const roObj = {};
            Object.defineProperty(roObj, "a", { value: 10, writable: false, enumerable: true, configurable: false });
            const r4ReadOnly = tally(roObj, stdKeys, 12) + ":" + roObj.a;
            let accWrites = 0;
            const accObj = {
                _v: 5,
                get a() { return this._v; },
                set a(v) { accWrites++; this._v = v; }
            };
            const r4Accessor = tally(accObj, stdKeys, 12) + ":" + accWrites + ":" + accObj._v;
            const sym = Symbol("k");
            const symObj = {};
            const r4Sym = tally(symObj, [sym, "a"], 10) + ":" + symObj[sym];

            // 5. Lexical loop captures (increment & decrement) + escaping vs overwritten allocObject + inlined allocArray.
            function makePair(x) { return [x, x + 1]; }
            function loopCapsAndAllocs(n) {
                const fns = [];
                for (let i = 0; i < n; i++) fns.push(() => i);
                let s = 0;
                for (const f of fns) s += f();
                const decFns = [];
                for (let j = 15; j > 0; j--) decFns.push(() => j);
                for (const f of decFns) s += f();
                // Escaping linked objects must stay distinct; overwritten plain objects reuse safely.
                let last = { v: 0, next: null };
                let temp = { x: 0, y: 0 };
                for (let i = 0; i < 30; i++) {
                    temp = { x: i, y: i * 2 };
                    last = { v: i + temp.x, next: i % 5 ? last : null };
                    const pair = makePair(i);
                    s += pair[0] + pair[1];
                }
                while (last) { s += last.v; last = last.next; }
                // Cyclic object literals allocated from the ordinary pool must register for cycle collection.
                for (let i = 0; i < 40; i++) {
                    const a = { id: i, peer: null };
                    const b = { id: i + 1, peer: a };
                    a.peer = b;
                    s += a.peer.peer.id;
                }
                return s + temp.x + temp.y;
            }
            let r5 = 0;
            for (let k = 0; k < 25; k++) r5 = loopCapsAndAllocs(40);

            [
                r1Warm, r1Break, bxBreak.a, bxBreak.b, bxBreak.c,
                r1Ret, bxRet.a, bxRet.b, bxRet.c,
                r1Overflow, bxOverflow.a, bxOverflow.b, bxOverflow.c,
                r2Warm, r2ProtoBreak, protoReturnHits,
                r3,
                r4Warm, r4ReadOnly, r4Accessor, r4Sym,
                r5,
            ].join("|");
            """

        let result = try context.evaluate(script)
        let refCtx = JSContext(limits: JSExecutionLimits(jitMode: .off))
        defer { refCtx.invalidate() }
        let ref = try refCtx.evaluate(script)
        guard case .string(let expected) = ref else {
            Issue.record("expected reference string")
            return
        }
        expectString(result, expected.text)
        #if arch(arm64) && os(macOS)
            #expect(context.interpreter.jitTelemetry.tier2CompiledFunctions >= 4)
        #endif
    }

    @Test(
        "Tier-2 native direct calls, spread/rest scalar replacement & fusion, depth-2 dynamic named caches, and inline-string register ops"
    )
    func tier2DirectBuiltinsSpreadRestDynamicNamedAndInlineStrings() throws {
        let context = JSContext(limits: JSExecutionLimits(jitMode: .tier2))
        defer { context.invalidate() }

        let script = """
            // 1. Direct string/array/Map builtins + step-bucket retry + String.prototype mutation deopt.
            function scanWords(text, limit) {
                let total = 0;
                const seen = new Map();
                for (let i = 0; i < limit; i++) {
                    const pos = i % (text.length - 3);
                    const piece = text.slice(pos, pos + 3);
                    const prev = seen.get(piece) ?? 0;
                    seen.set(piece, prev + 1);
                    total += piece.charCodeAt(0) + seen.get(piece);
                }
                return total + seen.size;
            }
            let r1Warm = 0;
            for (let k = 0; k < 25; k++) r1Warm = scanWords("abcdefghij012345", 120);
            const origSlice = String.prototype.slice;
            String.prototype.slice = function (a, b) { return origSlice.call(this, a, b).toUpperCase(); };
            const r1Mutated = scanWords("abcdefghij012345", 40);
            String.prototype.slice = origSlice;

            // 2. Non-escaping spread/rest + Object.keys(rest).length scalar replacement,
            //    and escaping fused allocSpreadObject with duplicate overrides, fresh array values,
            //    shape-change deopt, and cyclic object references.
            function foldRecords(n) {
                let sum = 0;
                for (let i = 0; i < n; i++) {
                    const src = { k1: i, k2: 2, k3: 3 };
                    const merged = { ...src, k2: i * 2, k4: 7 };
                    const { k1, ...tail } = merged;
                    sum += k1 + tail.k2 + tail.k4 + Object.keys(tail).length;
                }
                return sum;
            }
            let r2Scalar = 0;
            for (let k = 0; k < 25; k++) r2Scalar = foldRecords(200);

            function advanceState(state, step) {
                return {
                    ...state,
                    count: state.count + step,
                    recent: [...state.recent.slice(-3), step],
                };
            }
            function driveState(n, extraKey) {
                let st = extraKey ? { count: 0, recent: [], extra: 9 } : { count: 0, recent: [] };
                for (let i = 0; i < n; i++) st = advanceState(st, i);
                return st.count + st.recent.length + (st.extra ?? 0);
            }
            let r2Fused = 0;
            for (let k = 0; k < 30; k++) r2Fused = driveState(80, false);
            const r2ShapeChange = driveState(20, true);
            // Duplicate override keys in escaping spread literal must keep the last value.
            function dupSpread(src, v1, v2) {
                return { ...src, x: v1, x: v2 };
            }
            let r2Dup = 0;
            for (let k = 0; k < 60; k++) {
                const o = dupSpread({ x: 1, y: k }, k + 1, k + 10);
                r2Dup += o.x + o.y;
            }
            // Escaping spread storing an object reference that later forms a cycle.
            function cyclicSpread(n) {
                let acc = 0;
                for (let i = 0; i < n; i++) {
                    const seed = { id: i, link: null };
                    const copy = { ...seed, link: seed };
                    seed.link = copy;
                    acc += copy.link.link.id;
                }
                return acc;
            }
            let r2Cycle = 0;
            for (let k = 0; k < 25; k++) r2Cycle = cyclicSpread(50);

            // 3. Local class hierarchy with private field + depth-2 inherited method & dynamic slot writes.
            function runLocalBus(steps) {
                class Hub {
                    #subs = new Map();
                    sub(topic, fn) {
                        const list = this.#subs.get(topic) ?? [];
                        list.push(fn);
                        this.#subs.set(topic, list);
                    }
                    pub(topic, ...args) {
                        for (const fn of this.#subs.get(topic) ?? []) fn(...args);
                    }
                }
                class Ledger extends Hub {
                    constructor(init) {
                        super();
                        this.val = init;
                    }
                    apply(delta) {
                        this.val = { n: this.val.n + delta, hist: [...this.val.hist.slice(-3), delta] };
                        this.pub("tick", this.val, delta);
                    }
                }
                const ledger = new Ledger({ n: 0, hist: [] });
                let observed = 0;
                ledger.sub("tick", (v, d) => { observed += v.n + d; });
                for (let i = 0; i < steps; i++) ledger.apply(i % 7);
                return observed + ledger.val.n + ledger.val.hist.length;
            }
            let r3Bus = 0;
            for (let k = 0; k < 25; k++) r3Bus = runLocalBus(60);

            // 4. Inline ASCII, empty, non-ASCII, and heap strings across register copies,
            //    property writes, pooled object literals, and recursive returns.
            function walkStrings(depth, kind, label) {
                const holder = { kind, label, count: depth };
                if (depth <= 0) {
                    holder.kind = "leaf";
                    return holder.kind.length + holder.label.length;
                }
                const nextKind = depth % 4 === 0 ? "" : depth % 4 === 1 ? "short" : depth % 4 === 2 ? "caf\\u00e9" : "heap_string_exceeding_inline_bytes_" + depth;
                holder.kind = nextKind;
                holder.label = depth & 1 ? "1234567890123" : holder.kind;
                const child = walkStrings(depth - 1, holder.kind, holder.label);
                return child + holder.kind.length + holder.label.length + holder.count;
            }
            let r4Strings = 0;
            for (let k = 0; k < 60; k++) r4Strings = walkStrings(18, "root", "init");

            [
                r1Warm, r1Mutated,
                r2Scalar, r2Fused, r2ShapeChange, r2Dup, r2Cycle,
                r3Bus,
                r4Strings,
            ].join("|");
            """

        let result = try context.evaluate(script)
        let refCtx = JSContext(limits: JSExecutionLimits(jitMode: .off))
        defer { refCtx.invalidate() }
        let ref = try refCtx.evaluate(script)
        guard case .string(let expected) = ref else {
            Issue.record("expected reference string")
            return
        }
        expectString(result, expected.text)
        #if arch(arm64) && os(macOS)
            #expect(context.interpreter.jitTelemetry.tier2CompiledFunctions >= 4)
        #endif
    }

    @Test func remI32NegZeroElisionPreservesSemantics() throws {
        let context = JSContext(limits: JSExecutionLimits(jitMode: .auto))
        defer { context.invalidate() }
        let refCtx = JSContext(limits: JSExecutionLimits(jitMode: .off))
        defer { refCtx.invalidate() }

        // 1. Remainder whose -0.0 result is unobservable (feeds mulI32(3) then subI32(odd))
        //    stays compiled in Tier-2 without deopting when dividend hits -1009.
        let insensitiveScript = """
            function runInsensitive() {
                let a = 1, b = 2;
                for (let i = 0; i < 2000; i++) {
                    a += i;
                    a %= 1009;
                    a *= 3;
                    b <<= 1;
                    b &= 1023;
                    b |= 1;
                    a -= b;
                    b ^= a & 15;
                }
                return a + b * 7;
            }
            let total1 = 0;
            for (let r = 0; r < 60; r++) total1 += runInsensitive();
            total1;
            """
        let got1 = try context.evaluate(insensitiveScript)
        let exp1 = try refCtx.evaluate(insensitiveScript)
        guard case .number(let n1) = exp1 else {
            Issue.record("expected number")
            return
        }
        expectNumber(got1, n1)
        #if arch(arm64) && os(macOS)
            #expect(context.interpreter.jitTelemetry.tier2CompiledFunctions >= 1)
            #expect(context.interpreter.jitTelemetry.tier2DeoptimizedFunctions == 0)
        #endif

        // 2. Remainder whose -0.0 result flows into a possibly-zero subtraction and double
        //    negation at 0 fall back to inline float64 ops on recompile with exact semantics.
        let recompileScript = """
            function run() {
                let a = 1, b = 2;
                for (let i = 0; i < 2000; i++) {
                    a += i;
                    a %= 1009;
                    a *= 3;
                    a -= b;
                    b <<= 1;
                    b &= 1023;
                    b |= 1;
                    b ^= a & 15;
                    a = +a;
                    b = -(-b);
                }
                return a + b * 7;
            }
            let total2 = 0;
            for (let r = 0; r < 80; r++) total2 += run();
            total2;
            """
        let gotRec = try context.evaluate(recompileScript)
        let expRec = try refCtx.evaluate(recompileScript)
        guard case .number(let nRec) = expRec else {
            Issue.record("expected number")
            return
        }
        expectNumber(gotRec, nRec)
        #if arch(arm64) && os(macOS)
            #expect(context.interpreter.jitTelemetry.tier2DeoptimizedFunctions <= 1)
        #endif

        // 3. Remainder whose -0.0 result IS observable must still preserve -0.0.
        let observableScript = """
            function negZeroRem(x) { return x % 4; }
            let hits = 0;
            for (let i = 0; i < 120; i++) {
                const v = negZeroRem(i === 100 ? -8 : i);
                if (Object.is(v, -0)) hits++;
            }
            hits;
            """
        expectNumber(try context.evaluate(observableScript), 1)
        expectNumber(try refCtx.evaluate(observableScript), 1)
    }

    @Test func inlineConstStringStrictEqAndFusedBranch() throws {
        let context = JSContext(limits: JSExecutionLimits(jitMode: .auto))
        defer { context.invalidate() }
        let refCtx = JSContext(limits: JSExecutionLimits(jitMode: .off))
        defer { refCtx.invalidate() }

        let script = """
            function classify(items) {
                let score = 0;
                for (let i = 0; i < items.length; i++) {
                    const v = items[i];
                    if (v === "") score += 1;
                    else if (v === "alpha") score += 2;
                    else if (v === "beta-value") score += 3;
                    else if (v === "1234567890123") score += 5;
                    else if (v === "caf\\u00e9") score += 7;
                    else if (v !== "other") score += 11;
                    switch (v) {
                    case "alpha": score += 13; break;
                    case "beta-value": score += 17; break;
                    case "": score += 19; break;
                    case "longer-than-inline-string-value": score += 23; break;
                    default: score += 29;
                    }
                }
                return score;
            }
            const inputs = [
                "", "alpha", "beta-value", "1234567890123", "caf\\u00e9",
                "other", "longer-than-inline-string-value", "longer-" + "than-inline-string-value",
                "alp" + "ha", 0, 1, null, undefined, false, true, { a: 1 },
            ];
            let out = 0;
            for (let r = 0; r < 250; r++) out += classify(inputs);
            out;
            """
        let got = try context.evaluate(script)
        let exp = try refCtx.evaluate(script)
        guard case .number(let expected) = exp else {
            Issue.record("expected number")
            return
        }
        expectNumber(got, expected)
        #if arch(arm64) && os(macOS)
            #expect(context.interpreter.jitTelemetry.tier2CompiledFunctions >= 1)
            #expect(context.interpreter.jitTelemetry.tier2DeoptimizedFunctions == 0)
        #endif
    }

    @Test func stringScanningKnownStringStaysInTier2() throws {
        let context = JSContext(limits: JSExecutionLimits(jitMode: .auto))
        defer { context.invalidate() }
        let refCtx = JSContext(limits: JSExecutionLimits(jitMode: .off))
        defer { refCtx.invalidate() }

        let script = """
            function scanTokens(text) {
                let sum = 0;
                let i = 0;
                while (i < text.length) {
                    const ch = text[i];
                    if (ch === " ") { i++; continue; }
                    if (ch >= "0" && ch <= "9") {
                        let j = i;
                        while (text[j] >= "0" && text[j] <= "9") j++;
                        sum += +text.slice(i, j);
                        i = j;
                        continue;
                    }
                    if (ch >= "a" && ch <= "z") {
                        let j = i;
                        while (text[j] >= "a" && text[j] <= "z") j++;
                        sum += text.slice(i, j).length;
                        i = j;
                        continue;
                    }
                    sum += 1;
                    i++;
                }
                return sum;
            }
            const sample = "let x = 12; let y = x + 34; while (x < 50) { x = x + 1; y = y + x; } ";
            let total = 0;
            for (let r = 0; r < 120; r++) total += scanTokens(sample);
            total;
            """
        let got = try context.evaluate(script)
        let exp = try refCtx.evaluate(script)
        guard case .number(let expected) = exp else {
            Issue.record("expected number")
            return
        }
        expectNumber(got, expected)
        #if arch(arm64) && os(macOS)
            #expect(context.interpreter.jitTelemetry.tier2CompiledFunctions >= 1)
            #expect(context.interpreter.jitTelemetry.tier2DeoptimizedFunctions == 0)
        #endif
    }
}
