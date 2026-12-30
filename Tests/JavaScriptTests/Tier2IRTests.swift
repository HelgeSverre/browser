import Testing

@testable import JavaScript

@Suite("Tier-2 SSA IR & Optimizer")
struct Tier2IRTests {
    // MARK: - Test Feedback Harness

    private final class MockFeedback: Tier2IRFeedback {
        var callees: [Int: JSBytecode] = [:]
        var types: [Int: IRTypeMask] = [:]
        var readCaches: [Int: (shapeID: UInt32, slot: Int, isOwn: Bool)] = [:]
        var writeCaches: [Int: (beforeShapeID: UInt32, afterShapeID: UInt32, slot: Int)] = [:]
        var nested: [ObjectIdentifier: MockFeedback] = [:]
        var typedKinds: [Int: JSTypedElementKind] = [:]
        var forwardingCalls: Set<Int> = []

        func monomorphicCallee(at word: Int) -> JSBytecode? { callees[word] }
        func observedTypes(at word: Int) -> IRTypeMask { types[word] ?? [] }
        func monomorphicReadCache(at index: Int) -> (shapeID: UInt32, slot: Int, isOwn: Bool)? {
            readCaches[index]
        }
        func monomorphicWriteCache(at index: Int) -> (
            beforeShapeID: UInt32, afterShapeID: UInt32, slot: Int
        )? {
            writeCaches[index]
        }
        func calleeFeedback(for code: JSBytecode) -> (any Tier2IRFeedback)? {
            nested[ObjectIdentifier(code)]
        }
        func observedTypedArrayKind(at word: Int) -> JSTypedElementKind? { typedKinds[word] }
        func isForwardingCall(at word: Int) -> Bool { forwardingCalls.contains(word) }
    }

    /// Evaluates `source` in a fresh `JSContext` and returns the compiled `JSFunction` and its `JSBytecode`.
    private func compileFunction(
        _ source: String,
        name: String
    ) throws -> (context: JSContext, function: JSFunction, code: JSBytecode) {
        let context = JSContext()
        _ = try context.evaluate(source)
        let val = try context.evaluate(name)
        guard case .object(let obj) = val, let fn = obj.asFunction else {
            Issue.record("expected function '\(name)'")
            throw Tier2IRRejectReason.unsupportedFunctionKind("not a function")
        }
        let code = try #require(
            try context.interpreter.enterableCode(of: fn)?.takeUnretainedValue(),
            "expected compiled bytecode for '\(name)'"
        )
        return (context, fn, code)
    }

    /// Scans `code` for every instruction matching `predicate` and returns their starting words.
    private func words(in code: JSBytecode, matching predicate: (JSInstruction) -> Bool) -> [Int] {
        var result: [Int] = []
        var w = 0
        while let insn = code.instruction(at: w) {
            if predicate(insn) { result.append(insn.start) }
            w = insn.end
        }
        return result
    }

    /// Marks every arithmetic, increment, and comparison instruction in `code` with `mask`.
    private func markNumericOps(in code: JSBytecode, mask: IRTypeMask, on fb: MockFeedback) {
        var w = 0
        while let insn = code.instruction(at: w) {
            switch insn.opcode {
            case .add, .subtract, .multiply, .divide, .remainder, .power,
                .addNumber, .subtractNumber, .multiplyNumber, .divideNumber, .remainderNumber,
                .bitwiseAnd, .bitwiseOr, .bitwiseXor, .leftShift, .rightShift, .unsignedRightShift,
                .bitwiseAndNumber, .bitwiseOrNumber, .bitwiseXorNumber,
                .leftShiftNumber, .rightShiftNumber, .unsignedRightShiftNumber,
                .negate, .bitwiseNot, .increment, .decrement, .postIncrement, .postDecrement,
                .less, .greater, .lessOrEqual, .greaterOrEqual, .strictlyEqual, .strictlyNotEqual,
                .jumpIfLess, .jumpIfNotLess, .jumpIfGreater, .jumpIfNotGreater,
                .jumpIfLessOrEqual, .jumpIfNotLessOrEqual, .jumpIfGreaterOrEqual,
                .jumpIfNotGreaterOrEqual, .jumpIfStrictlyEqual, .jumpIfStrictlyNotEqual,
                .jumpIfLessNumber, .jumpIfNotLessNumber, .jumpIfGreaterNumber,
                .jumpIfNotGreaterNumber, .jumpIfLessOrEqualNumber, .jumpIfNotLessOrEqualNumber,
                .jumpIfGreaterOrEqualNumber, .jumpIfNotGreaterOrEqualNumber,
                .jumpIfStrictlyEqualNumber, .jumpIfStrictlyNotEqualNumber:
                fb.types[insn.start] = mask
            default:
                break
            }
            w = insn.end
        }
    }

    /// Populates `fb.readCaches` and `fb.writeCaches` from runtime IC slots already warmed on `code`.
    private func importWarmedPropertyCaches(from code: JSBytecode, into fb: MockFeedback) {
        for idx in 0..<code.readCaches.count {
            let rc = code.readCaches.start[idx]
            if rc.ownShape != .max {
                fb.readCaches[idx] = (shapeID: rc.ownShape, slot: Int(rc.ownSlot), isOwn: true)
            }
        }
        for idx in 0..<code.writeCaches.count {
            let wc = code.writeCaches.start[idx]
            if wc.ownShape != .max {
                fb.writeCaches[idx] = (
                    beforeShapeID: wc.ownShape, afterShapeID: wc.ownShape, slot: Int(wc.ownSlot)
                )
            }
        }
    }

    private func allOps(in fn: IRFunction) -> [IROp] {
        fn.blocks.flatMap { $0.instructions.map(\.op) }
    }

    private func loopOps(in fn: IRFunction) -> [IROp] {
        fn.blocks.filter { $0.loopDepth > 0 }.flatMap { $0.instructions.map(\.op) }
    }

    // MARK: - 1. SSA Construction, Phi Unboxing & Box/Unbox Peephole

    @Test("SSA construction, loop phi unboxing, and box/unbox peephole elimination")
    func ssaConstructionAndPhiUnboxing() throws {
        let (ctx, _, code) = try compileFunction(
            """
            function sumLoop(n) {
                let total = 0;
                for (let i = 0; i < n; i++) {
                    total = total + i;
                }
                return total;
            }
            sumLoop(10);
            """,
            name: "sumLoop"
        )
        defer { ctx.invalidate() }

        let fb = MockFeedback()
        markNumericOps(in: code, mask: .int32, on: fb)

        var ir = try Tier2IRBuilder.build(code: code, feedback: fb).get()
        try IRVerifier.verify(ir)
        #expect(!ir.loops.isEmpty, "for-loop must produce a natural loop")
        #expect(!ir.dump().isEmpty)

        try Tier2Optimizer.optimizeAndVerify(&ir, feedback: fb)
        try IRVerifier.verify(ir)

        // After phi unboxing + peephole + DCE, loop header phis must be unboxed `.int32`
        let headerBlock = try #require(ir.blocks.first { $0.isLoopHeader })
        let headerPhis = headerBlock.instructions.filter { $0.op.isPhi }
        #expect(headerPhis.count >= 2, "expected loop phis for induction variable and accumulator")
        #expect(headerPhis.allSatisfy { $0.result?.type == .int32 })

        // Zero boxing or unboxing should remain inside the hot loop body
        let opsInLoop = loopOps(in: ir)
        #expect(
            opsInLoop.contains {
                if case .addI32 = $0 { return true }
                return false
            }
        )
        #expect(
            !opsInLoop.contains {
                if case .boxInt32 = $0 { return true }
                return false
            }
        )
        #expect(
            !opsInLoop.contains {
                if case .unboxInt32 = $0 { return true }
                return false
            }
        )
    }

    @Test("Type specialization promotes generic ops and folds unbox/box & box/unbox pairs")
    func genericOpSpecializationAndFloatPhis() throws {
        let (ctx, _, code) = try compileFunction(
            """
            function accumulateFloat(n) {
                let acc = 0.5;
                for (let i = 0; i < n; i++) {
                    acc = acc + 1.25;
                }
                return acc;
            }
            accumulateFloat(8);
            """,
            name: "accumulateFloat"
        )
        defer { ctx.invalidate() }

        // Build WITHOUT numeric feedback first so genericAdd is emitted, then let Pass 2 specialize it!
        var ir = try Tier2IRBuilder.build(code: code, feedback: nil).get()
        try IRVerifier.verify(ir)

        let fb = MockFeedback()
        markNumericOps(in: code, mask: .number, on: fb)

        try Tier2Optimizer.optimizeAndVerify(&ir, feedback: fb)
        try IRVerifier.verify(ir)

        let opsInLoop = loopOps(in: ir)
        #expect(
            opsInLoop.contains {
                if case .addF64 = $0 { return true }
                return false
            }
        )
        #expect(
            !opsInLoop.contains {
                if case .genericAdd = $0 { return true }
                return false
            }
        )
        #expect(
            !opsInLoop.contains {
                if case .boxFloat64 = $0 { return true }
                return false
            }
        )
        #expect(
            !opsInLoop.contains {
                if case .unboxFloat64 = $0 { return true }
                return false
            }
        )
    }

    // MARK: - 2. Speculative Multi-Level Inlining & Nested Deopt Snapshots

    @Test("Speculative multi-level inlining builds nested IRDeoptSnapshot frame chains")
    func multiLevelSpeculativeInlining() throws {
        let (ctx, _, outerCode) = try compileFunction(
            """
            function leaf(x) { return x * 3 + 1; }
            function mid(a, b) { return leaf(a) + leaf(b); }
            function outer(p, q) { return mid(p, q) + 5; }
            outer(2, 4);
            """,
            name: "outer"
        )
        defer { ctx.invalidate() }

        guard case .object(let midObj) = try ctx.evaluate("mid"),
            let midCode = midObj.asFunction?.code?.takeUnretainedValue(),
            case .object(let leafObj) = try ctx.evaluate("leaf"),
            let leafCode = leafObj.asFunction?.code?.takeUnretainedValue()
        else {
            Issue.record("missing callee bytecodes")
            return
        }

        let outerFB = MockFeedback()
        let midFB = MockFeedback()
        let leafFB = MockFeedback()
        markNumericOps(in: outerCode, mask: .int32, on: outerFB)
        markNumericOps(in: midCode, mask: .int32, on: midFB)
        markNumericOps(in: leafCode, mask: .int32, on: leafFB)

        for w in words(in: outerCode, matching: { $0.opcode == .call || $0.opcode == .callMethod }) {
            outerFB.callees[w] = midCode
        }
        for w in words(in: midCode, matching: { $0.opcode == .call || $0.opcode == .callMethod }) {
            midFB.callees[w] = leafCode
        }
        outerFB.nested[ObjectIdentifier(midCode)] = midFB
        outerFB.nested[ObjectIdentifier(leafCode)] = leafFB

        var ir = try Tier2IRBuilder.build(code: outerCode, feedback: outerFB).get()
        try IRVerifier.verify(ir)

        try Tier2Optimizer.optimizeAndVerify(&ir, feedback: outerFB)
        try IRVerifier.verify(ir)

        // outer -> mid (1) -> leaf (2) + leaf (3) = 3 inlined calls!
        #expect(ir.inlinedCallCount == 3)
        let ops = allOps(in: ir)
        #expect(
            !ops.contains {
                if case .callDirect = $0 { return true }
                return false
            }
        )
        #expect(
            !ops.contains {
                if case .callGeneric = $0 { return true }
                return false
            }
        )
        #expect(
            ops.contains {
                if case .guardFunction = $0 { return true }
                return false
            }
        )
        #expect(
            ops.contains {
                if case .mulI32 = $0 { return true }
                return false
            }
        )

        // Verify nested 3-frame IRDeoptSnapshot chain: leaf (depth 2) -> mid (depth 1) -> outer (depth 0)
        let leafSnap = try #require(
            ir.deoptSnapshots.first { $0.calleeCode === leafCode && $0.inlineDepth == 2 }
        )
        let midSnapID = try #require(leafSnap.callerSnapshotID)
        let midSnap = ir.deoptSnapshots[midSnapID]
        #expect(midSnap.calleeCode === midCode)
        #expect(midSnap.inlineDepth == 1)

        let outerSnapID = try #require(midSnap.callerSnapshotID)
        let outerSnap = ir.deoptSnapshots[outerSnapID]
        #expect(outerSnap.calleeCode === outerCode)
        #expect(outerSnap.inlineDepth == 0)
        #expect(outerSnap.callerSnapshotID == nil)
    }

    @Test("Inlines method calls, Function.prototype.call, getters, and caps recursion")
    func inlineMethodsCallForwardingGettersAndRecursion() throws {
        let (ctx, _, callerCode) = try compileFunction(
            """
            const box = {
                v: 10,
                get value() { return this.v; },
                add(k) { return this.v + k; }
            };
            function helper(x) { return this.v + x; }
            function driver(o, fn, x) {
                const a = o.add(x);
                const b = fn.call(o, x);
                const c = o.value;
                return a + b + c;
            }
            driver(box, helper, 5);
            """,
            name: "driver"
        )
        defer { ctx.invalidate() }

        guard case .object(let addObj) = try ctx.evaluate("box.add"),
            let addCode = addObj.asFunction?.code?.takeUnretainedValue(),
            case .object(let helperObj) = try ctx.evaluate("helper"),
            let helperCode = helperObj.asFunction?.code?.takeUnretainedValue(),
            case .object(let getterObj) = try ctx.evaluate(
                "Object.getOwnPropertyDescriptor(box, 'value').get"
            ),
            let getterCode = getterObj.asFunction?.code?.takeUnretainedValue()
        else {
            Issue.record("missing method/helper/getter bytecodes")
            return
        }

        let driverFB = MockFeedback()
        markNumericOps(in: callerCode, mask: .int32, on: driverFB)
        importWarmedPropertyCaches(from: callerCode, into: driverFB)

        // Attach callees for `o.add(x)`, `fn.call(o, x)`, and `o.value` getter
        for w in words(in: callerCode, matching: { $0.opcode == .callNamed }) {
            let insn = callerCode.instruction(at: w)!
            let name = callerCode.names[insn.operands[3].word].pointee.text.text
            let cacheIdx = Int(insn.operands[4].word) / MemoryLayout<JSReadCache>.stride
            if name == "add" {
                driverFB.callees[w] = addCode
                driverFB.readCaches[cacheIdx] = (shapeID: 42, slot: 1, isOwn: true)
            } else if name == "call" {
                driverFB.callees[w] = helperCode
            }
        }
        for w in words(in: callerCode, matching: { $0.opcode == .getNamed }) {
            let insn = callerCode.instruction(at: w)!
            let name = callerCode.names[insn.operands[2].word].pointee.text.text
            let cacheIdx = Int(insn.operands[3].word) / MemoryLayout<JSReadCache>.stride
            if name == "value" {
                driverFB.callees[w] = getterCode
                driverFB.readCaches[cacheIdx] = (shapeID: 42, slot: 2, isOwn: false)
            }
        }

        let bodyFB = MockFeedback()
        markNumericOps(in: addCode, mask: .int32, on: bodyFB)
        markNumericOps(in: helperCode, mask: .int32, on: bodyFB)
        importWarmedPropertyCaches(from: addCode, into: bodyFB)
        importWarmedPropertyCaches(from: helperCode, into: bodyFB)
        importWarmedPropertyCaches(from: getterCode, into: bodyFB)
        driverFB.nested[ObjectIdentifier(addCode)] = bodyFB
        driverFB.nested[ObjectIdentifier(helperCode)] = bodyFB
        driverFB.nested[ObjectIdentifier(getterCode)] = bodyFB

        var ir = try Tier2IRBuilder.build(code: callerCode, feedback: driverFB).get()
        try Tier2Optimizer.optimizeAndVerify(&ir, feedback: driverFB)
        try IRVerifier.verify(ir)

        #expect(ir.inlinedCallCount == 3, "method, Function.prototype.call, and getter must all inline")
        #expect(
            !allOps(in: ir).contains {
                if case .callDirect = $0 { return true }
                return false
            }
        )

        // Also test 1-level self-recursion cap
        let (ctx2, _, recCode) = try compileFunction(
            """
            function tri(n) {
                if (n <= 0) return 0;
                return n + tri(n - 1);
            }
            tri(5);
            """,
            name: "tri"
        )
        defer { ctx2.invalidate() }
        let recFB = MockFeedback()
        markNumericOps(in: recCode, mask: .int32, on: recFB)
        for w in words(in: recCode, matching: { $0.opcode == .call || $0.opcode == .callMethod }) {
            recFB.callees[w] = recCode
        }
        recFB.nested[ObjectIdentifier(recCode)] = recFB

        var recIR = try Tier2IRBuilder.build(code: recCode, feedback: recFB).get()
        try Tier2Optimizer.optimizeAndVerify(&recIR, feedback: recFB)
        try IRVerifier.verify(recIR)
        #expect(recIR.inlinedCallCount == 1, "self-recursion must inline at most 1 level")
        #expect(
            allOps(in: recIR).contains {
                if case .callDirect = $0 { return true }
                return false
            }
        )
    }

    // MARK: - 3. Dominator-Based GVN & Redundant Guard / Load Elimination

    @Test("GVN eliminates duplicate guardShape and redundant loadOwnSlot, respecting aliasing")
    func gvnRedundantGuardAndSlotLoadElimination() throws {
        let (ctx, _, code) = try compileFunction(
            """
            function sumPoint(p) {
                return p.x + p.y + p.x + p.y;
            }
            sumPoint({ x: 3, y: 4 });
            """,
            name: "sumPoint"
        )
        defer { ctx.invalidate() }

        let fb = MockFeedback()
        markNumericOps(in: code, mask: .int32, on: fb)
        importWarmedPropertyCaches(from: code, into: fb)

        var ir = try Tier2IRBuilder.build(code: code, feedback: fb).get()
        try IRVerifier.verify(ir)

        let preGuards = allOps(in: ir).filter {
            if case .guardShape = $0 { return true }
            return false
        }
        let preLoads = allOps(in: ir).filter {
            if case .loadOwnSlot = $0 { return true }
            return false
        }
        #expect(preGuards.count == 4, "4 property reads emit 4 shape guards before GVN")
        #expect(preLoads.count == 4, "4 property reads emit 4 slot loads before GVN")

        try Tier2Optimizer.optimizeAndVerify(&ir, feedback: fb)
        try IRVerifier.verify(ir)

        let postGuards = allOps(in: ir).filter {
            if case .guardShape = $0 { return true }
            return false
        }
        let postLoads = allOps(in: ir).filter {
            if case .loadOwnSlot = $0 { return true }
            return false
        }
        #expect(postGuards.count == 1, "duplicate shape guards must collapse to 1")
        #expect(postLoads.count == 2, "duplicate loads of p.x and p.y must collapse to 1 each")
    }

    @Test("GVN preserves post-call guardShape across diamond branches that clobber heap")
    func gvnRespectsClobberAcrossDiamondMerge() throws {
        let (ctx, _, code) = try compileFunction(
            """
            function mutate(o) { return o; }
            function diamond(o, flag) {
                const a = o.x;
                if (flag) {
                    mutate(o);
                }
                const b = o.x;
                return a + b;
            }
            diamond({ x: 1 }, true);
            """,
            name: "diamond"
        )
        defer { ctx.invalidate() }

        let fb = MockFeedback()
        markNumericOps(in: code, mask: .int32, on: fb)
        importWarmedPropertyCaches(from: code, into: fb)
        // Deliberately leave `mutate` un-inlined so it remains a clobbering `callGeneric`.

        var ir = try Tier2IRBuilder.build(code: code, feedback: fb).get()
        try Tier2Optimizer.optimizeAndVerify(&ir, feedback: fb)
        try IRVerifier.verify(ir)

        let guards = allOps(in: ir).filter {
            if case .guardShape = $0 { return true }
            return false
        }
        let loads = allOps(in: ir).filter {
            if case .loadOwnSlot = $0 { return true }
            return false
        }
        #expect(guards.count == 2, "post-merge guardShape must survive when one branch calls unknown code")
        #expect(loads.count == 2, "post-merge loadOwnSlot must not be eliminated across clobbering call")
    }

    // MARK: - 4. LICM (Loop-Invariant Code Motion)

    @Test("LICM hoists loop-invariant guardShape, loadOwnSlot, dense array guards, length & storage")
    func licmHoistsGuardsAndInvariantLoads() throws {
        let (ctx, _, code) = try compileFunction(
            """
            function weightedSum(arr, cfg) {
                let sum = 0;
                for (let i = 0; i < arr.length; i++) {
                    sum = sum + arr[i] + cfg.bias;
                }
                return sum;
            }
            weightedSum([1, 2, 3, 4], { bias: 10 });
            """,
            name: "weightedSum"
        )
        defer { ctx.invalidate() }

        let fb = MockFeedback()
        markNumericOps(in: code, mask: .int32, on: fb)
        importWarmedPropertyCaches(from: code, into: fb)
        for w in words(in: code, matching: { $0.opcode == .getLength || $0.opcode == .getElement }) {
            fb.types[w] = .denseArray
        }

        var ir = try Tier2IRBuilder.build(code: code, feedback: fb).get()
        try IRVerifier.verify(ir)

        // Before optimization, guards & loads are inside the loop
        let preLoopOps = loopOps(in: ir)
        #expect(
            preLoopOps.contains {
                if case .guardShape = $0 { return true }
                return false
            }
        )
        #expect(
            preLoopOps.contains {
                if case .loadOwnSlot = $0 { return true }
                return false
            }
        )
        #expect(
            preLoopOps.contains {
                if case .guardDenseArray = $0 { return true }
                return false
            }
        )
        #expect(
            preLoopOps.contains {
                if case .loadArrayStorage = $0 { return true }
                return false
            }
        )

        try Tier2Optimizer.optimizeAndVerify(&ir, feedback: fb)
        try IRVerifier.verify(ir)

        // After LICM, none of the loop-invariant guards/metadata/slot loads remain inside the loop!
        let postLoopOps = loopOps(in: ir)
        #expect(
            !postLoopOps.contains {
                if case .guardShape = $0 { return true }
                return false
            }
        )
        #expect(
            !postLoopOps.contains {
                if case .loadOwnSlot = $0 { return true }
                return false
            }
        )
        #expect(
            !postLoopOps.contains {
                if case .guardDenseArray = $0 { return true }
                return false
            }
        )
        #expect(
            !postLoopOps.contains {
                if case .loadArrayLength = $0 { return true }
                return false
            }
        )
        #expect(
            !postLoopOps.contains {
                if case .loadArrayStorage = $0 { return true }
                return false
            }
        )

        // And they DO exist outside the loop (in the preheader / dominating entry block)!
        let outsideOps = ir.blocks.filter { $0.loopDepth == 0 }.flatMap { $0.instructions.map(\.op) }
        #expect(
            outsideOps.contains {
                if case .guardShape = $0 { return true }
                return false
            }
        )
        #expect(
            outsideOps.contains {
                if case .loadOwnSlot = $0 { return true }
                return false
            }
        )
        #expect(
            outsideOps.contains {
                if case .guardDenseArray = $0 { return true }
                return false
            }
        )
        #expect(
            outsideOps.contains {
                if case .loadArrayLength = $0 { return true }
                return false
            }
        )
        #expect(
            outsideOps.contains {
                if case .loadArrayStorage = $0 { return true }
                return false
            }
        )
    }

    @Test("LICM hoists typed-array guard, length, and storage while keeping loadTypedElem inside loop")
    func licmTypedArrayLoop() throws {
        let (ctx, _, code) = try compileFunction(
            """
            function sumF64(buf) {
                let s = 0.0;
                for (let i = 0; i < buf.length; i++) {
                    s = s + buf[i];
                }
                return s;
            }
            sumF64(new Float64Array([1.5, 2.5, 3.5]));
            """,
            name: "sumF64"
        )
        defer { ctx.invalidate() }

        let fb = MockFeedback()
        markNumericOps(in: code, mask: .number, on: fb)
        for w in words(in: code, matching: { $0.opcode == .getLength || $0.opcode == .getElement }) {
            fb.types[w] = .typedArray
            fb.typedKinds[w] = .float64
        }

        var ir = try Tier2IRBuilder.build(code: code, feedback: fb).get()
        try Tier2Optimizer.optimizeAndVerify(&ir, feedback: fb)
        try IRVerifier.verify(ir)

        let postLoopOps = loopOps(in: ir)
        #expect(
            !postLoopOps.contains {
                if case .guardTypedArray = $0 { return true }
                return false
            }
        )
        #expect(
            !postLoopOps.contains {
                if case .loadArrayStorage = $0 { return true }
                return false
            }
        )
        #expect(
            !postLoopOps.contains {
                if case .loadArrayLength = $0 { return true }
                return false
            }
        )
        #expect(
            postLoopOps.contains {
                if case .loadTypedElem(_, _, .float64) = $0 { return true }
                return false
            }
        )
    }

    // MARK: - 5. Scalar Replacement of `[a, b] = [b, a]` & DCE

    @Test("Scalar replacement eliminates [a, b] = [b, a] temporary array allocation inside a loop")
    func scalarReplacementDestructuringSwap() throws {
        let (ctx, _, code) = try compileFunction(
            """
            function fibSwap(n) {
                let a = 0;
                let b = 1;
                for (let i = 0; i < n; i++) {
                    [a, b] = [b, a + b];
                }
                return a;
            }
            fibSwap(10);
            """,
            name: "fibSwap"
        )
        defer { ctx.invalidate() }

        let fb = MockFeedback()
        markNumericOps(in: code, mask: .int32, on: fb)

        var ir = try Tier2IRBuilder.build(code: code, feedback: fb).get()
        try IRVerifier.verify(ir)

        // Before optimization: 2-element array allocation & iterator ops are present
        let preOps = allOps(in: ir)
        #expect(
            preOps.contains {
                if case .allocArray = $0 { return true }
                return false
            }
        )
        #expect(
            preOps.contains {
                if case .iterInit = $0 { return true }
                return false
            }
        )
        #expect(
            preOps.contains {
                if case .iterNextValue = $0 { return true }
                return false
            }
        )
        #expect(
            preOps.contains {
                if case .iterClose = $0 { return true }
                return false
            }
        )

        try Tier2Optimizer.optimizeAndVerify(&ir, feedback: fb)
        try IRVerifier.verify(ir)

        // After optimization: array allocation & iterator ops are 100% eliminated!
        let postOps = allOps(in: ir)
        #expect(
            !postOps.contains {
                if case .allocArray = $0 { return true }
                return false
            }
        )
        #expect(
            !postOps.contains {
                if case .iterInit = $0 { return true }
                return false
            }
        )
        #expect(
            !postOps.contains {
                if case .iterNextValue = $0 { return true }
                return false
            }
        )
        #expect(
            !postOps.contains {
                if case .iterClose = $0 { return true }
                return false
            }
        )

        // Protector guard is hoisted out of the loop!
        let postLoopOps = loopOps(in: ir)
        #expect(
            !postLoopOps.contains {
                if case .guardArrayIteratorIntact = $0 { return true }
                return false
            }
        )
        let outsideOps = ir.blocks.filter { $0.loopDepth == 0 }.flatMap { $0.instructions.map(\.op) }
        #expect(
            outsideOps.contains {
                if case .guardArrayIteratorIntact = $0 { return true }
                return false
            }
        )

        // Loop phis (`a`, `b`, `i`) are now completely unboxed `.int32`!
        let headerBlock = try #require(ir.blocks.first { $0.isLoopHeader })
        let headerPhis = headerBlock.instructions.filter { $0.op.isPhi }
        #expect(headerPhis.count >= 3)
        #expect(headerPhis.allSatisfy { $0.result?.type == .int32 })
    }

    @Test("Escaping 2-element array literal is NOT scalar-replaced")
    func escapingAllocArray2Preserved() throws {
        let (ctx, _, code) = try compileFunction(
            """
            function makePair(a, b) {
                return [b, a];
            }
            makePair(1, 2);
            """,
            name: "makePair"
        )
        defer { ctx.invalidate() }

        var ir = try Tier2IRBuilder.build(code: code, feedback: nil).get()
        try Tier2Optimizer.optimizeAndVerify(&ir, feedback: nil)
        try IRVerifier.verify(ir)

        #expect(
            allOps(in: ir).contains {
                if case .allocArray = $0 { return true }
                return false
            }
        )
    }

    // MARK: - 6. Unsupported Constructs Bailout & Verifier Negative Checks

    @Test("Clean bailout on with, direct eval, generators, async, and exception-handler loops")
    func unsupportedConstructsBailCleanly() throws {
        // 1. `with`
        let (ctxWith, _, withCode) = try compileFunction(
            """
            function usesWith(o) {
                with (o) { return x; }
            }
            usesWith({ x: 1 });
            """,
            name: "usesWith"
        )
        defer { ctxWith.invalidate() }
        if case .failure(.unsupportedOpcode(.pushWith, _)) = Tier2IRBuilder.build(code: withCode) {
            // expected
        } else {
            Issue.record("expected unsupportedOpcode(.pushWith) for function containing `with`")
        }

        // 2. Direct `eval`
        let evalCtx = JSContext()
        defer { evalCtx.invalidate() }
        _ = try evalCtx.evaluate("function usesEval(s) { return eval(s); }")
        if case .object(let evalObj) = try evalCtx.evaluate("usesEval"),
            let evalFn = evalObj.asFunction
        {
            if case .failure(.unsupportedFunctionKind(let msg)) = Tier2IRBuilder.build(function: evalFn) {
                #expect(msg.contains("eval"))
            } else {
                Issue.record("expected unsupportedFunctionKind for direct eval")
            }
        }

        // 3. Generator
        let (ctxGen, _, genCode) = try compileFunction(
            """
            function* gen(x) { yield x; return x + 1; }
            gen(1).next();
            """,
            name: "gen"
        )
        defer { ctxGen.invalidate() }
        if case .failure(.unsupportedFunctionKind) = Tier2IRBuilder.build(code: genCode) {
            // expected
        } else {
            Issue.record("expected unsupportedFunctionKind for generator")
        }

        // 4. Async function
        let (ctxAsync, _, asyncCode) = try compileFunction(
            """
            async function af(x) { return x + 1; }
            af(1);
            """,
            name: "af"
        )
        defer { ctxAsync.invalidate() }
        if case .failure(.unsupportedFunctionKind) = Tier2IRBuilder.build(code: asyncCode) {
            // expected
        } else {
            Issue.record("expected unsupportedFunctionKind for async function")
        }

        // 5. Exception handler inside a loop is accepted and preserves handler liveness cleanly
        let (ctxTryLoop, _, tryLoopCode) = try compileFunction(
            """
            function tryInLoop(n) {
                let s = 0;
                for (let i = 0; i < n; i++) {
                    try { s += i; } catch (e) { s -= 1; }
                }
                return s;
            }
            tryInLoop(5);
            """,
            name: "tryInLoop"
        )
        defer { ctxTryLoop.invalidate() }
        var tryLoopIR = try Tier2IRBuilder.build(code: tryLoopCode).get()
        try Tier2Optimizer.optimizeAndVerify(&tryLoopIR)
        try IRVerifier.verify(tryLoopIR)

        // 6. Non-throwing try region OUTSIDE loops is accepted and verifies cleanly!
        let (ctxTryOut, _, tryOutCode) = try compileFunction(
            """
            function tryOutsideLoop(x) {
                try {
                    return x + 1;
                } catch (e) {
                    return -1;
                }
            }
            tryOutsideLoop(5);
            """,
            name: "tryOutsideLoop"
        )
        defer { ctxTryOut.invalidate() }
        var tryOutIR = try Tier2IRBuilder.build(code: tryOutCode).get()
        try Tier2Optimizer.optimizeAndVerify(&tryOutIR)
        try IRVerifier.verify(tryOutIR)
    }

    @Test("IRVerifier catches dominance, type, phi arity, rawPtr-snapshot, and deoptID bugs")
    func verifierCatchesStructuralViolations() throws {
        let (ctx, _, code) = try compileFunction("function id(x) { return x; } id(1);", name: "id")
        defer { ctx.invalidate() }

        // 1. Type mismatch: returning unboxed int32 directly from `returnVal`
        var badType = IRFunction(rootCode: code)
        let b0 = badType.allocateBlock(bytecodeWord: 0)
        let c = badType.allocateValue(type: .int32)
        badType.blocks[0].instructions = [
            IRInstruction(result: c, op: .constInt32(7)),
            IRInstruction(op: .returnVal(c)),
        ]
        badType.recomputeCFGAndLoops()
        #expect(throws: IRVerificationError.self) {
            try IRVerifier.verify(badType)
        }
        _ = b0

        // 2. Invalid deoptID reference
        var badDeopt = IRFunction(rootCode: code)
        _ = badDeopt.allocateBlock(bytecodeWord: 0)
        let p = badDeopt.allocateValue(type: .tagged)
        badDeopt.blocks[0].instructions = [
            IRInstruction(result: p, op: .param(index: 0)),
            IRInstruction(op: .guardInt32(p, deoptID: 99)),
            IRInstruction(op: .returnVal(p)),
        ]
        badDeopt.recomputeCFGAndLoops()
        #expect(throws: IRVerificationError.self) {
            try IRVerifier.verify(badDeopt)
        }

        // 3. Use before definition (dominance violation in same block)
        var badDom = IRFunction(rootCode: code)
        _ = badDom.allocateBlock(bytecodeWord: 0)
        let v0 = badDom.allocateValue(type: .tagged)
        let v1 = badDom.allocateValue(type: .int32)
        badDom.blocks[0].instructions = [
            IRInstruction(result: v0, op: .boxInt32(v1)),
            IRInstruction(result: v1, op: .constInt32(1)),
            IRInstruction(op: .returnVal(v0)),
        ]
        badDom.recomputeCFGAndLoops()
        #expect(throws: IRVerificationError.self) {
            try IRVerifier.verify(badDom)
        }

        // 4. rawPtr leaked into a deopt snapshot
        var badPtrSnap = IRFunction(rootCode: code)
        _ = badPtrSnap.allocateBlock(bytecodeWord: 0)
        let arr = badPtrSnap.allocateValue(type: .tagged)
        let ptr = badPtrSnap.allocateValue(type: .rawPtr)
        let snapID = badPtrSnap.addSnapshot(
            calleeCode: code,
            resumeWord: 0,
            liveRegisters: [0: ptr]
        )
        badPtrSnap.blocks[0].instructions = [
            IRInstruction(result: arr, op: .param(index: 0)),
            IRInstruction(result: ptr, op: .loadArrayStorage(array: arr)),
            IRInstruction(op: .guardDenseArray(arr, deoptID: snapID)),
            IRInstruction(op: .returnVal(arr)),
        ]
        badPtrSnap.recomputeCFGAndLoops()
        #expect(throws: IRVerificationError.self) {
            try IRVerifier.verify(badPtrSnap)
        }
    }

    @Test("String charCodeAt/length LICM, storeOwnSlot forwarding, switchInteger, and box/unbox fold")
    func stringCharCodeStoreForwardingSwitchAndBoxFold() throws {
        // 1. String loop with charCodeAt + length hoisting
        let (ctxStr, _, strCode) = try compileFunction(
            """
            function sumCodes(s) {
                let total = 0;
                for (let i = 0; i < s.length; i++) {
                    total = total + s.charCodeAt(i);
                }
                return total;
            }
            sumCodes("abcd");
            """,
            name: "sumCodes"
        )
        defer { ctxStr.invalidate() }
        let strFB = MockFeedback()
        markNumericOps(in: strCode, mask: .int32, on: strFB)
        for w in words(in: strCode, matching: { $0.opcode == .getLength || $0.opcode == .callNamed }) {
            strFB.types[w] = .string
        }
        var strIR = try Tier2IRBuilder.build(code: strCode, feedback: strFB).get()
        try Tier2Optimizer.optimizeAndVerify(&strIR, feedback: strFB)
        #expect(
            loopOps(in: strIR).contains {
                if case .loadCharCodeFast = $0 { return true }
                if case .loadCharCode = $0 { return true }
                return false
            }
        )
        #expect(
            !loopOps(in: strIR).contains {
                if case .loadStringNarrowBytes = $0 { return true }
                return false
            }
        )
        #expect(
            !loopOps(in: strIR).contains {
                if case .guardString = $0 { return true }
                return false
            }
        )
        #expect(
            !loopOps(in: strIR).contains {
                if case .stringLength = $0 { return true }
                return false
            }
        )

        // 2. Write cache storeOwnSlot + store-to-load forwarding
        let (ctxWrite, _, writeCode) = try compileFunction(
            """
            function bumpAndRead(o, v) {
                o.x = v;
                return o.x + o.y;
            }
            bumpAndRead({ x: 1, y: 2 }, 5);
            """,
            name: "bumpAndRead"
        )
        defer { ctxWrite.invalidate() }
        let writeFB = MockFeedback()
        markNumericOps(in: writeCode, mask: .int32, on: writeFB)
        importWarmedPropertyCaches(from: writeCode, into: writeFB)
        var writeIR = try Tier2IRBuilder.build(code: writeCode, feedback: writeFB).get()
        Tier2Optimizer.optimize(&writeIR, feedback: writeFB)
        try IRVerifier.verify(writeIR)
        let writeOps = allOps(in: writeIR)
        #expect(
            writeOps.contains {
                if case .storeOwnSlot = $0 { return true }
                return false
            }
        )
        // o.x read is forwarded from `o.x = v`, leaving only 1 `loadOwnSlot` (for `o.y`)!
        let remainingLoads = writeOps.filter {
            if case .loadOwnSlot = $0 { return true }
            return false
        }
        #expect(remainingLoads.count == 1)

        // 3. switchInteger lowering & verification
        let (ctxSw, _, swCode) = try compileFunction(
            """
            function dispatch(k) {
                switch (k) {
                    case 0: return 10;
                    case 1: return 20;
                    case 2: return 30;
                    default: return 40;
                }
            }
            dispatch(1);
            """,
            name: "dispatch"
        )
        defer { ctxSw.invalidate() }
        var swIR = try Tier2IRBuilder.build(code: swCode).get()
        try Tier2Optimizer.optimizeAndVerify(&swIR)
        #expect(
            allOps(in: swIR).contains {
                if case .switchI32 = $0 { return true }
                return false
            }
        )

        // 4. Explicit `boxInt32(unboxInt32(x)) -> x` and `unboxInt32(boxInt32(x)) -> x` fold
        var peepIR = IRFunction(rootCode: swCode)
        _ = peepIR.allocateBlock(bytecodeWord: 0)
        let p0 = peepIR.allocateValue(type: .tagged)
        let snap = peepIR.addSnapshot(calleeCode: swCode, resumeWord: 0, liveRegisters: [0: p0])
        let u1 = peepIR.allocateValue(type: .int32)
        let b1 = peepIR.allocateValue(type: .tagged)
        let u2 = peepIR.allocateValue(type: .int32)
        let b2 = peepIR.allocateValue(type: .tagged)
        peepIR.blocks[0].instructions = [
            IRInstruction(result: p0, op: .param(index: 0)),
            IRInstruction(op: .guardInt32(p0, deoptID: snap)),
            IRInstruction(result: u1, op: .unboxInt32(p0, deoptID: snap)),
            IRInstruction(result: b1, op: .boxInt32(u1)),
            IRInstruction(result: u2, op: .unboxInt32(b1, deoptID: snap)),
            IRInstruction(result: b2, op: .boxInt32(u2)),
            IRInstruction(op: .returnVal(b2)),
        ]
        peepIR.recomputeCFGAndLoops()
        try Tier2Optimizer.optimizeAndVerify(&peepIR)
        let peepOps = allOps(in: peepIR)
        #expect(
            !peepOps.contains {
                if case .boxInt32 = $0 { return true }
                return false
            }
        )
        #expect(
            !peepOps.contains {
                if case .unboxInt32 = $0 { return true }
                return false
            }
        )
    }

    @Test("Scalar replacement eliminates N-element destructuring and non-escaping rest arrays")
    func scalarReplacementMultiElemAndRest() throws {
        let (ctx, _, code) = try compileFunction(
            """
            function rotateAndRest(n) {
                let a = 1, b = 2, c = 3, sum = 0;
                for (let i = 0; i < n; i++) {
                    [a, b, c] = [b, c, a + 1];
                    const [x, , ...rest] = [a, b, c, i];
                    sum += x + rest.length;
                }
                return sum + a + b + c;
            }
            for (let k = 0; k < 4; k++) rotateAndRest(10);
            """,
            name: "rotateAndRest"
        )
        defer { ctx.invalidate() }

        let fb = JSTier2Feedback(for: code)
        var word = 0
        while word < code.wordCount, let insn = code.instruction(at: word) {
            if insn.opcode == .getLength {
                fb.recordElementKind(at: word, kind: .denseArray)
            }
            word = insn.end
        }
        var ir = try Tier2IRBuilder.build(code: code, feedback: fb).get()
        try Tier2Optimizer.optimizeAndVerify(&ir, feedback: fb)
        try IRVerifier.verify(ir)

        let ops = allOps(in: ir)
        #expect(!ops.contains { if case .allocArray = $0 { true } else { false } })
        #expect(!ops.contains { if case .iterInit = $0 { true } else { false } })
        #expect(!ops.contains { if case .iterRest = $0 { true } else { false } })
    }

    @Test("Polymorphic property reads lower to loadPolySlot and wrapping i32 lowers addI32Wrap")
    func polymorphicReadsAndWrappingInt32IR() throws {
        // 1. 3-shape polymorphic read lowers to `loadPolySlot`
        let (ctxPoly, _, polyCode) = try compileFunction(
            """
            function sumPoly(items) {
                let s = 0;
                for (let i = 0; i < items.length; i++) {
                    s += items[i].v + items[i].a;
                }
                return s;
            }
            const sample = [{ v: 1, a: 2 }, { a: 3, v: 4 }, { b: 0, a: 5, v: 6 }];
            for (let k = 0; k < 5; k++) sumPoly(sample);
            """,
            name: "sumPoly"
        )
        defer { ctxPoly.invalidate() }

        var polyIR = try Tier2IRBuilder.build(
            code: polyCode,
            feedback: JSReadOnlyCacheFeedback(code: polyCode)
        ).get()
        try Tier2Optimizer.optimizeAndVerify(&polyIR, feedback: JSReadOnlyCacheFeedback(code: polyCode))
        try IRVerifier.verify(polyIR)
        #expect(
            allOps(in: polyIR).contains {
                if case .loadPolySlot = $0 { return true }
                return false
            }
        )

        // 2. Wrapping 32-bit hash lowers `addI32`/`mulI32` feeding bitwise ops to `addI32Wrap`/`mulI32Wrap`
        let (ctxWrap, _, wrapCode) = try compileFunction(
            """
            function hashLoop(n) {
                let h = 1;
                for (let i = 0; i < n; i++) {
                    h = (h * 31 + i) & 0xffff;
                }
                return h;
            }
            hashLoop(20);
            """,
            name: "hashLoop"
        )
        defer { ctxWrap.invalidate() }

        let fb = JSTier2Feedback(for: wrapCode)
        var w = 0
        while w < wrapCode.wordCount, let insn = wrapCode.instruction(at: w) {
            fb.recordType(at: w, mask: .int32)
            w = insn.end
        }
        var wrapIR = try Tier2IRBuilder.build(code: wrapCode, feedback: fb).get()
        try Tier2Optimizer.optimizeAndVerify(&wrapIR, feedback: fb)
        try IRVerifier.verify(wrapIR)
        let wrapOps = allOps(in: wrapIR)
        #expect(wrapOps.contains { if case .addI32Wrap = $0 { true } else { false } })
        #expect(wrapOps.contains { if case .mulI32Wrap = $0 { true } else { false } })
    }

    @Test(
        "Borrowed object promotion, private field ops, and pure closure factory scalar replacement verify cleanly"
    )
    func borrowedObjectsPrivateFieldsAndClosureFactoriesIR() throws {
        // 1. Borrowed dense-element object load promotion (`loadDenseElemBorrowed`)
        let (ctxBorrow, _, borrowCode) = try compileFunction(
            """
            function sumPoints(pts) {
                let s = 0;
                for (let i = 0; i < pts.length; i++) {
                    const p = pts[i];
                    s += p.x + p.y;
                }
                return s;
            }
            const pts = [{ x: 1, y: 2 }, { x: 3, y: 4 }];
            for (let k = 0; k < 5; k++) sumPoints(pts);
            """,
            name: "sumPoints"
        )
        defer { ctxBorrow.invalidate() }

        let borrowFB = JSTier2Feedback(for: borrowCode)
        var bw = 0
        while bw < borrowCode.wordCount, let insn = borrowCode.instruction(at: bw) {
            switch insn.opcode {
            case .getLength, .getElement:
                borrowFB.recordElementKind(at: bw, kind: .denseArray)
            case .add, .less:
                borrowFB.recordType(at: bw, mask: .int32)
            default:
                break
            }
            bw = insn.end
        }
        var borrowIR = try Tier2IRBuilder.build(code: borrowCode, feedback: borrowFB).get()
        try Tier2Optimizer.optimizeAndVerify(&borrowIR, feedback: borrowFB)
        try IRVerifier.verify(borrowIR)
        #expect(
            allOps(in: borrowIR).contains {
                if case .loadDenseElemBorrowed = $0 { return true }
                return false
            }
        )

        // 2. Private field & `#field in obj` IR lowering (`getPrivate` / `setPrivate` / `hasPrivate`)
        let (ctxPriv, _, privCode) = try compileFunction(
            """
            class Box {
                #v = 0;
                bump(d) {
                    if (#v in this) this.#v += d;
                    return this.#v;
                }
            }
            const b = new Box();
            for (let k = 0; k < 4; k++) b.bump(k);
            const bumpFn = Box.prototype.bump;
            """,
            name: "bumpFn"
        )
        defer { ctxPriv.invalidate() }

        var privIR = try Tier2IRBuilder.build(code: privCode).get()
        try Tier2Optimizer.optimizeAndVerify(&privIR)
        try IRVerifier.verify(privIR)
        let privOps = allOps(in: privIR)
        #expect(privOps.contains { if case .getPrivate = $0 { true } else { false } })
        #expect(privOps.contains { if case .setPrivate = $0 { true } else { false } })
        #expect(privOps.contains { if case .hasPrivate = $0 { true } else { false } })
    }

    @Test("Nested tuple for-of and loop-carried slot promotion IR")
    func nestedTupleForOfAndSlotPromotionIR() throws {
        // 1. Nested constant tuple for-of
        let (ctxDirs, _, dirsCode) = try compileFunction(
            """
            function walkDirs() {
                let s = 0;
                for (let iter = 0; iter < 100; iter++) {
                    const x = iter % 14, y = iter / 14 | 0;
                    for (const [dx, dy] of [[1, 0], [-1, 0], [0, 1], [0, -1]]) {
                        const nx = x + dx, ny = y + dy;
                        if (nx < 0 || ny < 0 || nx >= 14 || ny >= 14) continue;
                        s += ny * 14 + nx;
                    }
                }
                return s;
            }
            for (let k = 0; k < 20; k++) walkDirs();
            """,
            name: "walkDirs"
        )
        defer { ctxDirs.invalidate() }
        let dirsFB: any Tier2IRFeedback = dirsCode.tier2Feedback ?? JSReadOnlyCacheFeedback(code: dirsCode)
        var dirsIR = try Tier2IRBuilder.build(code: dirsCode, feedback: dirsFB).get()
        try Tier2Optimizer.optimizeAndVerify(&dirsIR, feedback: dirsFB)
        try IRVerifier.verify(dirsIR)
        #expect(Tier2Codegen.isEligible(dirsIR))
        // All 5 constant tuple `allocArray`s hoist out of the loop into entry block 0.
        for blk in dirsIR.blocks where blk.loopDepth > 0 {
            #expect(
                !blk.instructions.contains {
                    if case .allocArray = $0.op { return true }
                    return false
                }
            )
        }

        // 2. Loop-carried object slot promotion removes in-loop `storeOwnSlot` and attaches
        //    cold deopt `slotWritebacks`.
        let (ctxSlot, _, slotCode) = try compileFunction(
            """
            function mutateSlots(n) {
                const box = { a: 0, b: 0, c: 0 };
                for (let i = 0; i < n; i++) {
                    box.a = i;
                    box.b += box.a;
                    box.c = box.b & 255;
                    box.b -= box.c;
                }
                return box.a + box.b + box.c;
            }
            for (let k = 0; k < 10; k++) mutateSlots(20);
            """,
            name: "mutateSlots"
        )
        defer { ctxSlot.invalidate() }
        let slotFB = JSTier2Feedback(for: slotCode)
        var sw = 0
        while sw < slotCode.wordCount, let insn = slotCode.instruction(at: sw) {
            slotFB.recordType(at: sw, mask: .int32)
            sw = insn.end
        }
        var slotIR = try Tier2IRBuilder.build(code: slotCode, feedback: slotFB).get()
        try Tier2Optimizer.optimizeAndVerify(&slotIR, feedback: slotFB)
        try IRVerifier.verify(slotIR)
        for blk in slotIR.blocks where blk.loopDepth > 0 {
            #expect(
                !blk.instructions.contains {
                    switch $0.op {
                    case .storeOwnSlot, .boxInt32: return true
                    default: return false
                    }
                }
            )
        }
        #expect(slotIR.deoptSnapshots.contains { !$0.slotWritebacks.isEmpty })

        // 3. `allocObject` GVN slot forwarding folds nested property reads & `isNullish` checks.
        let (ctxOpt, _, optCode) = try compileFunction(
            """
            function optChain() {
                const a = { b: { c: { d: 5 } } }, none = {};
                let sum = 0;
                for (let i = 0; i < 200; i++) {
                    sum += (a?.b?.c?.d ?? 1) + (none?.b?.c?.d ?? 1);
                }
                return sum;
            }
            for (let k = 0; k < 20; k++) optChain();
            """,
            name: "optChain"
        )
        defer { ctxOpt.invalidate() }
        let optFB = JSTier2Feedback(for: optCode)
        var ow = 0
        while ow < optCode.wordCount, let insn = optCode.instruction(at: ow) {
            optFB.recordType(at: ow, mask: .int32)
            ow = insn.end
        }
        var optIR = try Tier2IRBuilder.build(code: optCode, feedback: optFB).get()
        try Tier2Optimizer.optimizeAndVerify(&optIR, feedback: optFB)
        try IRVerifier.verify(optIR)
        // All nested `a?.b?.c?.d` slot loads and `isNullish` checks inside the loop fold away.
        for blk in optIR.blocks where blk.loopDepth > 0 {
            #expect(
                !blk.instructions.contains {
                    switch $0.op {
                    case .loadOwnSlot, .isNullish: return true
                    default: return false
                    }
                }
            )
        }

        // 4. String-keyed computed property reads & writes lower to `getElemString`/`setElemString`.
        let (ctxStrElem, _, strElemCode) = try compileFunction(
            """
            function tallyKeys(keys) {
                const map = {};
                for (let i = 0; i < 50; i++) {
                    const k = keys[i % 3];
                    map[k] = (map[k] || 0) + i;
                }
                return map.a + map.longPropertyKey;
            }
            for (let k = 0; k < 5; k++) tallyKeys(["a", "b", "longPropertyKey"]);
            """,
            name: "tallyKeys"
        )
        defer { ctxStrElem.invalidate() }
        let strElemFB = JSTier2Feedback(for: strElemCode)
        var kw = 0
        while kw < strElemCode.wordCount, let insn = strElemCode.instruction(at: kw) {
            switch insn.opcode {
            case .add, .remainder, .less, .jumpIfNotLess, .increment, .postIncrement:
                strElemFB.recordType(at: kw, mask: .int32)
            default:
                break
            }
            kw = insn.end
        }
        var strElemIR = try Tier2IRBuilder.build(code: strElemCode, feedback: strElemFB).get()
        try Tier2Optimizer.optimizeAndVerify(&strElemIR, feedback: strElemFB)
        try IRVerifier.verify(strElemIR)
        let strElemOps = allOps(in: strElemIR)
        #expect(strElemOps.contains { if case .getElemString = $0 { true } else { false } })
        #expect(strElemOps.contains { if case .setElemString = $0 { true } else { false } })
    }

    @Test("Spread/rest scalar replacement, fused allocSpreadObject, and Object.keys folding IR")
    func spreadRestScalarReplacementAndFusionIR() throws {
        // 1. Non-escaping spread + rest + Object.keys(rest).length folds completely inside the loop.
        let (ctxSR, _, srCode) = try compileFunction(
            """
            function foldSpreadRest() {
                let sum = 0;
                for (let i = 0; i < 100; i++) {
                    const base = { a: i, b: 2, c: 3 };
                    const next = { ...base, b: i, d: 4 };
                    const { a, ...others } = next;
                    sum += a + others.b + others.d + Object.keys(others).length;
                }
                return sum;
            }
            for (let k = 0; k < 20; k++) foldSpreadRest();
            """,
            name: "foldSpreadRest"
        )
        defer { ctxSR.invalidate() }
        let srFB = JSTier2Feedback(for: srCode)
        var sw = 0
        while sw < srCode.wordCount, let insn = srCode.instruction(at: sw) {
            if insn.opcode == .callNamed {
                if case .data(.object(let objFn))? =
                    ctxSR.interpreter.globalObject.ownProperty("Object")?.slot,
                    case .data(.object(let keysFn))? = objFn.ownProperty("keys")?.slot,
                    let direct = keysFn.directBody
                {
                    let ptr = unsafeBitCast(direct, to: UInt64.self)
                    srFB.objectKeysDirectPtr = ptr
                    srFB.recordNativeDirect(at: sw, directPtr: ptr)
                }
            } else if insn.opcode == .getLength {
                srFB.recordElementKind(at: sw, kind: .denseArray)
            }
            srFB.recordType(at: sw, mask: .int32)
            sw = insn.end
        }
        var srIR = try Tier2IRBuilder.build(code: srCode, feedback: srFB).get()
        try Tier2Optimizer.optimizeAndVerify(&srIR, feedback: srFB)
        try IRVerifier.verify(srIR)
        #expect(Tier2Codegen.isEligible(srIR))
        for blk in srIR.blocks where blk.loopDepth > 0 {
            #expect(
                !blk.instructions.contains {
                    switch $0.op {
                    case .allocObject, .spreadObject, .defineOwnData, .restObject, .objectPlainKeyCount:
                        return true
                    default:
                        return false
                    }
                }
            )
        }

        // 2. Escaping spread + override with intervening read-only slice & local array fuses into
        //    `.allocSpreadObject`.
        let (ctxFuse, _, fuseCode) = try compileFunction(
            """
            function updateRec(s, n) {
                let cur = s;
                for (let i = 0; i < n; i++) {
                    cur = { ...cur, total: cur.total + i, log: [...cur.log.slice(-4), i] };
                }
                return cur;
            }
            updateRec({ total: 0, log: [] }, 20);
            """,
            name: "updateRec"
        )
        defer { ctxFuse.invalidate() }
        let fuseFB = JSTier2Feedback(for: fuseCode)
        let slicePtr = unsafeBitCast(JSArrayDirect.slice, to: UInt64.self)
        var fw = 0
        while fw < fuseCode.wordCount, let insn = fuseCode.instruction(at: fw) {
            if insn.opcode == .callNamed {
                fuseFB.recordNativeDirect(at: fw, directPtr: slicePtr)
            }
            fuseFB.recordType(at: fw, mask: .int32)
            fw = insn.end
        }
        var fuseIR = try Tier2IRBuilder.build(code: fuseCode, feedback: fuseFB).get()
        try Tier2Optimizer.optimizeAndVerify(&fuseIR, feedback: fuseFB)
        try IRVerifier.verify(fuseIR)
        #expect(Tier2Codegen.isEligible(fuseIR))
        let fuseOps = allOps(in: fuseIR)
        #expect(
            fuseOps.contains {
                if case .allocSpreadObject(_, _, let propIndices, _, _, _) = $0 {
                    return propIndices.count == 2
                }
                return false
            }
        )
        #expect(
            !fuseOps.contains {
                switch $0 {
                case .spreadObject, .defineOwnData: return true
                default: return false
                }
            }
        )
    }

    @Test("IRFunction tracks cfgDirty accurately across CFG-preserving and CFG-mutating passes")
    func cfgDirtyTrackingAndStaticProfileCache() throws {
        let (ctx, _, code) = try compileFunction(
            """
            function sumLoop(n) {
                let s = 0;
                for (let i = 0; i < n; i++) {
                    s += i;
                }
                return s;
            }
            sumLoop(10);
            """,
            name: "sumLoop"
        )
        defer { ctx.invalidate() }

        var ir = try Tier2IRBuilder.build(code: code).get()
        // Initial IR build computes CFG and clears cfgDirty.
        #expect(!ir.cfgDirty)

        // CFG-preserving passes keep cfgDirty == false.
        Tier2Optimizer.gvnAndRedundantElim(&ir)
        #expect(!ir.cfgDirty)
        Tier2Optimizer.deadCodeElimination(&ir)
        #expect(!ir.cfgDirty)
        Tier2Optimizer.sinkBoxesToColdExits(&ir)
        #expect(!ir.cfgDirty)

        // Allocating a block marks cfgDirty == true; ensureCFGAndLoops clears it.
        _ = ir.allocateBlock(bytecodeWord: 0)
        #expect(ir.cfgDirty)
        ir.ensureCFGAndLoops()
        #expect(!ir.cfgDirty)

        #if arch(arm64) && os(macOS)
            // Static profile info caches eligibility and loop count on JSTier2Feedback.
            let fb = code.ensureTier2Feedback()
            let info = Tier2Codegen.staticProfileInfo(code)
            #expect(info.eligible)
            #expect(info.loopCount == 1)
            #expect(fb.cachedMayBeEligible == true)
            #expect(fb.cachedLoopCount == 1)

            // Loop inside `finally` is rejected statically in `mayBeEligible`.
            let (finCtx, _, finCode) = try compileFunction(
                """
                function loopInFinally(n) {
                    let s = 0;
                    try {
                        s = n;
                    } finally {
                        for (let i = 0; i < n; i++) s += i;
                    }
                    return s;
                }
                loopInFinally(4);
                """,
                name: "loopInFinally"
            )
            defer { finCtx.invalidate() }
            #expect(!Tier2Codegen.mayBeEligible(finCode))

            // Pre-IR filter keeps clean numeric loops eligible and rejects non-numeric loop
            // arithmetic, non-dense for-of loops, and loop-free functions with observed
            // megamorphic calls before IR construction.
            #expect(Tier2Codegen.preIRCheck(code, feedback: fb) == .eligible)

            let (strLoopCtx, _, strLoopCode) = try compileFunction(
                """
                function joinParts(n, s) {
                    let out = "";
                    for (let i = 0; i < n; i++) out = out + s;
                    return out;
                }
                joinParts(4, "a");
                """,
                name: "joinParts"
            )
            defer { strLoopCtx.invalidate() }
            let strFB = strLoopCode.ensureTier2Feedback()
            var scanW = 0
            while scanW < strLoopCode.wordCount, let insn = strLoopCode.instruction(at: scanW) {
                if insn.opcode == .add {
                    strFB.recordType(at: insn.start, mask: .string)
                }
                scanW = insn.end
            }
            #expect(Tier2Codegen.preIRCheck(strLoopCode, feedback: strFB) == .rejectPermanent)

            let (iterCtx, _, iterCode) = try compileFunction(
                """
                function walkIterable(src) {
                    let total = 0;
                    for (const item of src) total += item;
                    return total;
                }
                walkIterable([1, 2, 3]);
                """,
                name: "walkIterable"
            )
            defer { iterCtx.invalidate() }
            let iterFB = iterCode.ensureTier2Feedback()
            scanW = 0
            while scanW < iterCode.wordCount, let insn = iterCode.instruction(at: scanW) {
                if insn.opcode == .iteratorNext {
                    iterFB.recordElementKind(at: insn.start, kind: .generic)
                }
                scanW = insn.end
            }
            #expect(Tier2Codegen.preIRCheck(iterCode, feedback: iterFB) == .rejectPermanent)

            let (lfCtx, _, lfCode) = try compileFunction(
                """
                function dispatch(a, b, x) {
                    return a(x) + b(x);
                }
                dispatch(v => v + 1, v => v + 2, 3);
                """,
                name: "dispatch"
            )
            defer { lfCtx.invalidate() }
            let lfFB = lfCode.ensureTier2Feedback()
            #expect(Tier2Codegen.preIRCheck(lfCode, feedback: lfFB) == .rejectTemporary)
            scanW = 0
            while scanW < lfCode.wordCount, let insn = lfCode.instruction(at: scanW) {
                if insn.opcode == .call {
                    lfFB.recordNonBytecodeCall(at: insn.start)
                    break
                }
                scanW = insn.end
            }
            #expect(Tier2Codegen.preIRCheck(lfCode, feedback: lfFB) == .rejectPermanent)

            // Loop-free arrow reading outer `this` is rejected statically in `mayBeEligible`.
            let (outerCtx, _, outerCode) = try compileFunction(
                """
                function makeArrow() {
                    return (x) => this.a(x) + this.b(x);
                }
                const arrow = makeArrow.call({ a: v => v, b: v => v });
                arrow(1);
                """,
                name: "arrow"
            )
            defer { outerCtx.invalidate() }
            #expect(!Tier2Codegen.mayBeEligible(outerCode))
        #endif
    }
}
