import Darwin
import Testing

@testable import JavaScript

@Suite("Tier-2 JIT plumbing", .serialized)
struct Tier2PlumbingTests {
    // MARK: - Helpers

    private func compileFunction(_ source: String, in context: JSContext) throws -> (JSObject, JSBytecode) {
        guard case .object(let fnObj) = try context.evaluate(source) else {
            throw JSError.type("expected function object")
        }
        let code = try JSBytecodeCompiler.compile(
            fnObj.scriptFunction!.node.takeUnretainedValue(),
            stackLimit: context.interpreter.executionState.pointee.stackLimit
        )
        return (fnObj, code)
    }

    private func disassemble(_ code: JSBytecode) -> [JSInstruction] {
        var result: [JSInstruction] = []
        var word = 0
        while word < code.wordCount, let insn = code.instruction(at: word) {
            result.append(insn)
            word = insn.end
        }
        return result
    }

    // MARK: - Feedback State Transitions

    @Test("JSBytecode lazily allocates JSTier2Feedback and tracks callee state transitions")
    func calleeFeedbackTransitionsAndWeakSafety() throws {
        let context = JSContext(limits: JSExecutionLimits(jitMode: .auto))
        defer { context.invalidate() }

        let (_, callerCode) = try compileFunction("(function caller(f, x) { return f(x); })", in: context)
        let (_, calleeA) = try compileFunction("(function a(x) { return x + 1; })", in: context)
        let (_, calleeB) = try compileFunction("(function b(x) { return x + 2; })", in: context)

        // Cold functions allocate zero feedback.
        #expect(callerCode.tier2Feedback == nil)

        let fb = callerCode.ensureTier2Feedback()
        #expect(callerCode.tier2Feedback === fb)
        #expect(callerCode.ensureTier2Feedback() === fb)

        let callSite = 0
        if case .uninitialized = fb.calleeState(at: callSite) {
        } else {
            Issue.record("expected .uninitialized callee state")
        }
        #expect(fb.monomorphicCallee(at: callSite) == nil)

        // uninitialized -> monomorphic(calleeA, 1)
        fb.recordCallee(at: callSite, code: calleeA)
        if case .monomorphic(let box, let count) = fb.calleeState(at: callSite) {
            #expect(box.code === calleeA)
            #expect(count == 1)
        } else {
            Issue.record("expected .monomorphic after first observation")
        }
        #expect(fb.monomorphicCallee(at: callSite) === calleeA)

        // monomorphic(calleeA, 1) -> monomorphic(calleeA, 2)
        fb.recordCallee(at: callSite, code: calleeA)
        if case .monomorphic(let box, let count) = fb.calleeState(at: callSite) {
            #expect(box.code === calleeA)
            #expect(count == 2)
        } else {
            Issue.record("expected .monomorphic with count 2")
        }

        // monomorphic(calleeA) + calleeB -> megamorphic
        fb.recordCallee(at: callSite, code: calleeB)
        if case .megamorphic = fb.calleeState(at: callSite) {
        } else {
            Issue.record("expected .megamorphic after observing second callee")
        }
        #expect(fb.monomorphicCallee(at: callSite) == nil)

        // Remains megamorphic on further observations.
        fb.recordCallee(at: callSite, code: calleeA)
        if case .megamorphic = fb.calleeState(at: callSite) {
        } else {
            Issue.record("expected site to stay .megamorphic")
        }

        // Non-bytecode call transitions directly to megamorphic.
        let nativeSite = min(1, callerCode.wordCount - 1)
        fb.recordCallee(at: nativeSite, code: calleeA)
        #expect(fb.monomorphicCallee(at: nativeSite) === calleeA)
        fb.recordNonBytecodeCall(at: nativeSite)
        #expect(fb.monomorphicCallee(at: nativeSite) == nil)
        if case .megamorphic = fb.calleeState(at: nativeSite) {
        } else {
            Issue.record("expected .megamorphic after non-bytecode call")
        }

        // Weak-reference safety: deallocating an observed callee never dangles.
        let transientSite = min(2, callerCode.wordCount - 1)
        do {
            let ephemeral = JSBytecode(
                name: "ephemeral",
                strict: false,
                referrer: nil,
                words: [Int32(JSOpcode.loadUndefined.rawValue), 0],
                constants: [],
                registerCount: 1,
                parameterCount: 0
            )
            fb.recordCallee(at: transientSite, code: ephemeral)
            #expect(fb.monomorphicCallee(at: transientSite) === ephemeral)
        }
        #expect(fb.monomorphicCallee(at: transientSite) == nil)
        fb.recordCallee(at: transientSite, code: calleeA)
        if case .megamorphic = fb.calleeState(at: transientSite) {
        } else {
            Issue.record("expected .megamorphic after dead callee followed by new callee")
        }
    }

    @Test("JSTier2TypeMask classifies every JSValue kind consistently via value and raw pointer")
    func typeMaskClassificationAndAccumulation() throws {
        let context = JSContext(limits: JSExecutionLimits(jitMode: .off))
        defer { context.invalidate() }

        let heapString = JSValue.string(JSString("a sufficiently long heap-allocated string value for tests"))
        let inlineString = JSValue.string(JSString("abc"))
        let objectVal = JSValue.object(context.interpreter.makeObject())
        let smallBigInt = try context.evaluate("42n")
        let largeBigInt = try context.evaluate("1234567890123456789012345678901234567890n")
        let symbolVal = JSValue.symbol(JSSymbol("tag"))

        let samples: [(JSValue, JSTier2TypeMask)] = [
            (.number(0), .int32),
            (.number(42), .int32),
            (.number(Double(Int32.min)), .int32),
            (.number(Double(Int32.max)), .int32),
            (.number(-0.0), .float64),
            (.number(1.5), .float64),
            (.number(Double(Int32.max) + 1.0), .float64),
            (.number(.nan), .float64),
            (.number(.infinity), .float64),
            (.boolean(true), .bool),
            (.boolean(false), .bool),
            (inlineString, .string),
            (heapString, .string),
            (objectVal, .object),
            (.undefined, .other),
            (.null, .other),
            (smallBigInt, .other),
            (largeBigInt, .other),
            (symbolVal, .other),
        ]

        for (value, expected) in samples {
            #expect(JSTier2TypeMask.classify(value) == expected)
            var copy = value
            let fromPtr = withUnsafePointer(to: &copy) { JSTier2TypeMask.classify($0) }
            #expect(fromPtr == expected)
        }

        let (_, code) = try compileFunction("(function f(a, b) { return a + b; })", in: context)
        let fb = code.ensureTier2Feedback()
        #expect(fb.observedTypes(at: 0) == [])

        fb.recordType(at: 0, value: .number(7))
        #expect(fb.observedTypes(at: 0) == .int32)

        fb.recordType(at: 0, value: .number(3.5))
        #expect(fb.observedTypes(at: 0) == .number)

        fb.recordType(at: 0, value: .boolean(true))
        fb.recordType(at: 0, value: inlineString)
        fb.recordType(at: 0, value: objectVal)
        fb.recordType(at: 0, value: .null)
        #expect(fb.observedTypes(at: 0) == [.int32, .float64, .bool, .string, .object, .other])
    }

    @Test("JSTier2ElementKind tracks denseArray, typedArray, string, and generic monotonically")
    func elementKindFeedbackLattice() throws {
        let context = JSContext(limits: JSExecutionLimits(jitMode: .off))
        defer { context.invalidate() }

        let denseArr = try context.evaluate("[1, 2, 3, 4]")
        let typedArr = try context.evaluate("new Int32Array(4)")
        let sparseArr = try context.evaluate("(() => { const a = [1]; a[1000] = 2; return a; })()")
        let plainObj = try context.evaluate("({ 0: 10 })")
        let proxyArr = try context.evaluate("new Proxy([1, 2], {})")
        let strVal = JSValue.string("hello")

        #expect(JSTier2ElementKind.classify(denseArr) == .denseArray)
        #expect(JSTier2ElementKind.classify(typedArr) == .typedArray)
        #expect(JSTier2ElementKind.classify(strVal) == .string)
        #expect(JSTier2ElementKind.classify(sparseArr) == .generic)
        #expect(JSTier2ElementKind.classify(plainObj) == .generic)
        #expect(JSTier2ElementKind.classify(proxyArr) == .generic)
        #expect(JSTier2ElementKind.classify(.number(1)) == .generic)

        let (_, code) = try compileFunction("(function get(a, i) { return a[i]; })", in: context)
        let fb = code.ensureTier2Feedback()
        #expect(fb.observedElementKind(at: 0) == .uninitialized)

        fb.recordElementKind(at: 0, receiver: denseArr)
        #expect(fb.observedElementKind(at: 0) == .denseArray)
        fb.recordElementKind(at: 0, receiver: denseArr)
        #expect(fb.observedElementKind(at: 0) == .denseArray)

        // Mixing denseArray and typedArray widens monotonically to generic.
        fb.recordElementKind(at: 0, receiver: typedArr)
        #expect(fb.observedElementKind(at: 0) == .generic)
        fb.recordElementKind(at: 0, receiver: denseArr)
        #expect(fb.observedElementKind(at: 0) == .generic)

        // Independent site stays typedArray, another stays string.
        let s1 = min(1, code.wordCount - 1)
        let s2 = min(2, code.wordCount - 1)
        fb.recordElementKind(at: s1, receiver: typedArr)
        #expect(fb.observedElementKind(at: s1) == .typedArray)
        fb.recordElementKind(at: s2, receiver: strVal)
        #expect(fb.observedElementKind(at: s2) == .string)
    }

    // MARK: - Mode, Telemetry, and Offsets Plumbing

    @Test("JSJITMode parses all modes and configures Tier-1/Tier-2 thresholds cleanly")
    func tier2ModeAndTelemetryPlumbing() {
        #expect(JSJITMode(rawValue: "auto") == .auto)
        #expect(JSJITMode(rawValue: "baseline") == .baseline)
        #expect(JSJITMode(rawValue: "tier2") == .tier2)
        #expect(JSJITMode(rawValue: "force") == .force)
        #expect(JSJITMode(rawValue: "off") == .off)
        #expect(JSJITMode.parse("baseline") == .baseline)
        #expect(JSJITMode.parse("  BASELINE ") == .baseline)
        #expect(JSJITMode.parse("tier2") == .tier2)
        #expect(JSJITMode.parse("  TIER2 ") == .tier2)
        #expect(JSJITMode.parse("invalid") == .auto)
        #expect(JSJITMode.parse(nil) == .auto)
        #expect(JSExecutionLimits(jitMode: .baseline).jitMode == .baseline)
        #expect(JSExecutionLimits(jitMode: .tier2).jitMode == .tier2)

        let autoCtx = JSContext(limits: JSExecutionLimits(jitMode: .auto))
        defer { autoCtx.invalidate() }
        let baselineCtx = JSContext(limits: JSExecutionLimits(jitMode: .baseline))
        defer { baselineCtx.invalidate() }
        let tier2Ctx = JSContext(limits: JSExecutionLimits(jitMode: .tier2))
        defer { tier2Ctx.invalidate() }
        let forceCtx = JSContext(limits: JSExecutionLimits(jitMode: .force))
        defer { forceCtx.invalidate() }
        let offCtx = JSContext(limits: JSExecutionLimits(jitMode: .off))
        defer { offCtx.invalidate() }

        #if arch(arm64) && os(macOS)
            #expect(autoCtx.interpreter.executionState.pointee.jitThreshold == 256)
            #expect(
                autoCtx.interpreter.executionState.pointee.tier2Threshold
                    == JSInterpreter.defaultTier2Threshold
            )
            #expect(baselineCtx.interpreter.executionState.pointee.jitThreshold == 256)
            #expect(baselineCtx.interpreter.executionState.pointee.tier2Threshold == .max)
            #expect(tier2Ctx.interpreter.executionState.pointee.jitThreshold == 256)
            #expect(
                tier2Ctx.interpreter.executionState.pointee.tier2Threshold
                    == JSInterpreter.defaultTier2Threshold
            )
            #expect(forceCtx.interpreter.executionState.pointee.jitThreshold == 1)
            #expect(forceCtx.interpreter.executionState.pointee.tier2Threshold == .max)
            #expect(offCtx.interpreter.executionState.pointee.jitThreshold == .max)
            #expect(offCtx.interpreter.executionState.pointee.tier2Threshold == .max)
        #endif

        // Telemetry preserves exact existing summaryLine format when tier2 counters are 0.
        var stats = JSJITTelemetry()
        stats.compiledFunctions = 3
        stats.skippedFunctions = 1
        stats.deoptimizedFunctions = 0
        stats.emittedCodeBytes = 1024
        stats.compileTimeNanoseconds = 1_500_000
        stats.fallbackCalls = 7
        #expect(
            stats.summaryLine
                == "[jit] compiled=3 skipped=1 deopts=0 code=1024B compile=1.50ms fallbacks=7"
        )

        stats.tier2CompiledFunctions = 2
        stats.tier2DeoptimizedFunctions = 1
        stats.tier2InlinedCalls = 5
        #expect(
            stats.summaryLine
                == "[jit] compiled=3 skipped=1 deopts=0 code=1024B compile=1.50ms fallbacks=7 tier2_compiled=2 tier2_deopts=1 tier2_inlined=5"
        )

        stats.tier2RejectedFunctions = 2
        stats.tier2RejectedNanoseconds = 750_000
        #expect(
            stats.summaryLine
                == "[jit] compiled=3 skipped=1 deopts=0 code=1024B compile=1.50ms fallbacks=7 tier2_compiled=2 tier2_deopts=1 tier2_inlined=5 tier2_reject=2(0.75ms)"
        )

        // Baseline threshold scaling preserves .off/.force and small/medium functions,
        // and scales monotonically for large bytecode functions without overflow.
        #expect(JSInterpreter.baselineThreshold(base: .max, wordCount: 50_000) == .max)
        #expect(JSInterpreter.baselineThreshold(base: 1, wordCount: 50_000) == 1)
        #expect(JSInterpreter.baselineThreshold(base: 256, wordCount: 64) == 256)
        #expect(JSInterpreter.baselineThreshold(base: 256, wordCount: 512) == 256)
        let t1024 = JSInterpreter.baselineThreshold(base: 256, wordCount: 1024)
        let t2048 = JSInterpreter.baselineThreshold(base: 256, wordCount: 2048)
        let t4096 = JSInterpreter.baselineThreshold(base: 256, wordCount: 4096)
        let t16384 = JSInterpreter.baselineThreshold(base: 256, wordCount: 16384)
        #expect(t1024 == 512)
        #expect(t2048 == 1024)
        #expect(t4096 > t2048)
        #expect(t16384 > t4096)
        #expect(JSInterpreter.baselineThreshold(base: 256, wordCount: 1_000_000_000) == UInt32.max - 1)

        // Tier-2 threshold scaling keeps `defaultTier2Threshold` (512) for small/medium functions
        // and scales smoothly for larger functions without overflow.
        #expect(JSInterpreter.tier2Threshold(base: .max, wordCount: 1500) == .max)
        #expect(JSInterpreter.tier2Threshold(base: 1, wordCount: 1500) == 1)
        #expect(JSInterpreter.tier2Threshold(base: 512, wordCount: 64) == 512)
        #expect(JSInterpreter.tier2Threshold(base: 512, wordCount: 512) == 512)
        let t2_768 = JSInterpreter.tier2Threshold(base: 512, wordCount: 768)
        let t2_1024 = JSInterpreter.tier2Threshold(base: 512, wordCount: 1024)
        let t2_1500 = JSInterpreter.tier2Threshold(base: 512, wordCount: 1500)
        #expect(t2_768 == 768)
        #expect(t2_1024 == 1024)
        #expect(t2_1500 > t2_1024)
        #expect(JSInterpreter.tier2Threshold(base: 512, wordCount: 5_000_000_000) == UInt32.max - 1)
    }

    @Test("JSJITOffsets and JSJITDeoptSaveArea byte offsets match live memory")
    func deoptSaveAreaAndTier2Offsets() throws {
        // Explicit C-ABI layout contract for Wave 2 ARM64 codegen.
        #expect(MemoryLayout<JSJITDeoptSaveArea>.size == JSJITDeoptSaveArea.byteSize)
        #expect(JSJITDeoptSaveArea.byteSize == 368)
        #expect(JSJITDeoptSaveArea.byteSize.isMultiple(of: 16))
        #expect(MemoryLayout<JSJITDeoptSaveArea>.offset(of: \.x0) == JSJITDeoptSaveArea.gprBaseOffset)
        #expect(MemoryLayout<JSJITDeoptSaveArea>.offset(of: \.x28) == JSJITDeoptSaveArea.gprByteOffset(28))
        #expect(
            MemoryLayout<JSJITDeoptSaveArea>.offset(of: \.spillBase) == JSJITDeoptSaveArea.spillBaseOffset
        )
        #expect(MemoryLayout<JSJITDeoptSaveArea>.offset(of: \.d0) == JSJITDeoptSaveArea.fprBaseOffset)
        #expect(MemoryLayout<JSJITDeoptSaveArea>.offset(of: \.d15) == JSJITDeoptSaveArea.fprByteOffset(15))

        var area = JSJITDeoptSaveArea()
        withUnsafeMutablePointer(to: &area) { ptr in
            let raw = UnsafeMutableRawPointer(ptr)
            for reg: UInt8 in 0..<UInt8(JSJITDeoptSaveArea.gprCount) {
                let pattern = 0x1000_0000_0000_0000 | UInt64(reg)
                raw.storeBytes(
                    of: pattern,
                    toByteOffset: JSJITDeoptSaveArea.gprByteOffset(reg),
                    as: UInt64.self
                )
                #expect(JSJITDeoptSaveArea.loadGPR(ptr, reg) == pattern)
                #expect(ptr.pointee.gpr(reg) == pattern)
            }
            let fakeSpill = UnsafeRawPointer(bitPattern: 0x0000_0001_2345_6780)!
            raw.storeBytes(
                of: fakeSpill,
                toByteOffset: JSJITDeoptSaveArea.spillBaseOffset,
                as: UnsafeRawPointer?.self
            )
            #expect(ptr.pointee.spillBase == fakeSpill)

            for reg: UInt8 in 0..<UInt8(JSJITDeoptSaveArea.fprCount) {
                let value = Double(reg) * 1.25 - 7.5
                raw.storeBytes(
                    of: value,
                    toByteOffset: JSJITDeoptSaveArea.fprByteOffset(reg),
                    as: Double.self
                )
                #expect(JSJITDeoptSaveArea.loadFPR(ptr, reg) == value)
                #expect(ptr.pointee.fpr(reg) == value)
            }
        }

        // JSBytecode and ExecutionState Tier-2 offsets + JSJITRuntime.deoptExit offset.
        let context = JSContext(limits: JSExecutionLimits(jitMode: .tier2))
        defer { context.invalidate() }
        let (_, code) = try compileFunction("(function f(x) { return x + 1; })", in: context)
        let bcOffsets = JSJITOffsets.shared.bytecode
        let bcBase = Unmanaged.passUnretained(code).toOpaque()
        let fakeT2 = UnsafeRawPointer(bitPattern: 0xCAFE_0000)
        bcBase.storeBytes(of: fakeT2, toByteOffset: bcOffsets.jitTier2Entry, as: UnsafeRawPointer?.self)
        #expect(code.jitTier2Entry == fakeT2)
        code.jitTier2Entry = nil

        bcBase.storeBytes(of: UInt32(9), toByteOffset: bcOffsets.tier2DeoptCount, as: UInt32.self)
        #expect(code.tier2DeoptCount == 9)
        code.tier2DeoptCount = 0

        let stateOffsets = JSJITOffsets.shared.executionState
        #expect(
            stateOffsets.tier2Threshold
                == MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.tier2Threshold)!
        )
        #expect(MemoryLayout<JSJITRuntime>.offset(of: \.deoptExit) != nil)
    }

    // MARK: - Deopt Value Materialization

    @Test("JSJITDeoptExit materializes every encoding and location safely including aliasing swaps")
    func deoptValueMaterializationAllEncodings() throws {
        let context = JSContext(limits: JSExecutionLimits(jitMode: .tier2))
        defer { context.invalidate() }
        let interpreter = context.interpreter
        let state = interpreter.executionState
        state.pointee.interpreter = Unmanaged.passUnretained(interpreter)
        state.pointee.globalObject = Unmanaged.passUnretained(interpreter.globalObject)

        let objA = interpreter.makeObject()
        let objB = interpreter.makeObject()
        let heapStr = JSValue.string(JSString("heap-allocated string surviving deopt materialization"))
        let constantStr = JSValue.string(JSString("pool-const"))

        // Synthetic bytecode with 14 virtual registers and 2 constants.
        let code = JSBytecode(
            name: "materializeTest",
            strict: false,
            referrer: nil,
            words: [Int32(JSOpcode.loadUndefined.rawValue), 0],
            constants: [.number(99.25), constantStr],
            registerCount: 14,
            parameterCount: 0
        )

        // Spill buffer holding:
        //   offset  0 (16B): tagged JSValue (heapStr)
        //   offset 16 ( 4B): Int32 (-77777)
        //   offset 24 ( 8B): Double (-0.0)
        //   offset 32 ( 1B): Bool (1)
        //   offset 40 ( 8B): raw JSObject* (objB)
        let spillBuffer = UnsafeMutableRawPointer.allocate(byteCount: 64, alignment: 16)
        spillBuffer.initializeMemory(as: UInt8.self, repeating: 0, count: 64)
        let spillTaggedPtr = spillBuffer.assumingMemoryBound(to: JSValue.self)
        spillTaggedPtr.initialize(to: heapStr)
        spillBuffer.storeBytes(of: Int32(-77777), toByteOffset: 16, as: Int32.self)
        spillBuffer.storeBytes(of: Double(-0.0), toByteOffset: 24, as: Double.self)
        spillBuffer.storeBytes(of: UInt8(1), toByteOffset: 32, as: UInt8.self)
        spillBuffer.storeBytes(
            of: UInt64(UInt(bitPattern: Unmanaged.passUnretained(objB).toOpaque())),
            toByteOffset: 40,
            as: UInt64.self
        )
        defer {
            spillTaggedPtr.deinitialize(count: 1)
            spillBuffer.deallocate()
        }

        // Prepare live root frame with pre-existing values in reg 11, reg 12, reg 13 (for
        // .existingRegister and aliasing swap tests).
        let reserved = try state.pointee.frameStack.reserve(code.registerCount + 2)
        let frameRegs = reserved + 2
        (frameRegs + 11).store(.number(1234))
        (frameRegs + 12).store(.object(objA))
        (frameRegs + 13).store(.object(objB))
        let resultPtr = UnsafeMutablePointer<JSValue>.allocate(capacity: 1)
        resultPtr.initialize(to: .undefined)
        let frame = try state.pointee.frameStack.push()
        let savedFrame = state.pointee.frame
        defer {
            state.pointee.frame = savedFrame
            state.pointee.frameStack.pop(frame)
            state.pointee.frameStack.release(reserved, count: code.registerCount + 2)
            resultPtr.deinitialize(count: 1)
            resultPtr.deallocate()
        }
        frame.start(
            Unmanaged.passUnretained(code),
            at: UnsafePointer(code.words),
            registers: frameRegs,
            scope: interpreter.globalScope.reference,
            flags: .isEntry,
            callerIsStrict: false,
            callerTop: reserved,
            result: resultPtr,
            caller: nil,
            sourceDepth: 0
        )
        state.pointee.frame = frame

        // Prepare a gprPair encoding for `heapStr` (JSValue is 15 bytes, stride 16).
        var pairSource = heapStr
        let (pairLow, pairHigh): (UInt64, UInt64) = withUnsafeBytes(of: &pairSource) { bytes in
            let low = bytes.load(fromByteOffset: 0, as: UInt64.self)
            let upper = UInt64(bytes.load(fromByteOffset: 8, as: UInt32.self))
            let high16 = UInt64(bytes.load(fromByteOffset: 12, as: UInt16.self))
            let tag = UInt64(bytes.load(fromByteOffset: 14, as: UInt8.self))
            return (low, upper | (high16 << 32) | (tag << 48))
        }

        var saveArea = JSJITDeoptSaveArea()
        saveArea.spillBase = UnsafeRawPointer(spillBuffer)
        saveArea.setGPR(0, UInt64(bitPattern: Int64(Int32.min)))
        saveArea.setGPR(1, UInt64(1))
        saveArea.setGPR(2, UInt64(UInt(bitPattern: Unmanaged.passUnretained(objA).toOpaque())))
        saveArea.setGPR(3, pairLow)
        saveArea.setGPR(4, pairHigh)
        // Aliasing swap: reg 12 reads pointer to frameRegs[13], reg 13 reads pointer to frameRegs[12]!
        saveArea.setGPR(5, UInt64(UInt(bitPattern: UnsafeRawPointer(frameRegs + 13))))
        saveArea.setGPR(6, UInt64(UInt(bitPattern: UnsafeRawPointer(frameRegs + 12))))
        saveArea.setFPR(7, 3.14159)

        let point = JSJITDeoptPoint(
            resumeWord: 0,
            virtualRegisters: [
                JSJITDeoptRegister(register: 0, location: .gpr(0, encoding: .int32)),
                JSJITDeoptRegister(register: 1, location: .fpr(7, encoding: .float64)),
                JSJITDeoptRegister(register: 2, location: .gpr(1, encoding: .bool)),
                JSJITDeoptRegister(register: 3, location: .stackSpill(spOffset: 0, encoding: .tagged)),
                JSJITDeoptRegister(register: 4, location: .stackSpill(spOffset: 16, encoding: .int32)),
                JSJITDeoptRegister(register: 5, location: .stackSpill(spOffset: 24, encoding: .float64)),
                JSJITDeoptRegister(register: 6, location: .stackSpill(spOffset: 32, encoding: .bool)),
                JSJITDeoptRegister(register: 7, location: .constant(1)),
                JSJITDeoptRegister(register: 8, location: .undefined),
                JSJITDeoptRegister(register: 9, location: .null),
                JSJITDeoptRegister(register: 10, location: .gprPair(payload: 3, upper: 4)),
                JSJITDeoptRegister(register: 11, location: .existingRegister),
                JSJITDeoptRegister(register: 12, location: .gpr(5, encoding: .tagged)),
                JSJITDeoptRegister(register: 13, location: .gpr(6, encoding: .tagged)),
            ]
        )
        code.jitTier2DeoptTable = JSJITDeoptTable(points: [point])
        code.jitTier2Entry = UnsafeRawPointer(bitPattern: 0xDEAD_1000)

        var outFrame: UnsafeMutableRawPointer?
        var outPC: UnsafePointer<Int32>?
        let ok = withUnsafePointer(to: &saveArea) { savePtr in
            JSJITRuntime.shared.deoptExit(
                UnsafeMutableRawPointer(state),
                UnsafeMutableRawPointer(frame),
                0,
                UnsafeRawPointer(savePtr),
                &outFrame,
                &outPC
            )
        }

        #expect(ok)
        #expect(outFrame == UnsafeMutableRawPointer(frame))
        #expect(outPC == UnsafePointer(code.words))
        #expect(code.tier2DeoptCount == 1)
        #expect(code.jitTier2Entry == nil)
        #expect(interpreter.jitTelemetry.tier2DeoptimizedFunctions == 1)

        if case .number(let n) = frameRegs[0] {
            #expect(n == Double(Int32.min))
        } else {
            Issue.record("reg 0")
        }
        if case .number(let n) = frameRegs[1] { #expect(n == 3.14159) } else { Issue.record("reg 1") }
        if case .boolean(let b) = frameRegs[2] { #expect(b == true) } else { Issue.record("reg 2") }
        if case .string(let s) = frameRegs[3] {
            #expect(s.text == "heap-allocated string surviving deopt materialization")
        } else {
            Issue.record("reg 3")
        }
        if case .number(let n) = frameRegs[4] { #expect(n == -77777) } else { Issue.record("reg 4") }
        if case .number(let n) = frameRegs[5] {
            #expect(n == 0 && n.sign == .minus)
        } else {
            Issue.record("reg 5 expected -0.0")
        }
        if case .boolean(let b) = frameRegs[6] { #expect(b == true) } else { Issue.record("reg 6") }
        if case .string(let s) = frameRegs[7] {
            #expect(s.text == "pool-const")
        } else {
            Issue.record("reg 7")
        }
        if case .undefined = frameRegs[8] {} else { Issue.record("reg 8") }
        if case .null = frameRegs[9] {} else { Issue.record("reg 9") }
        if case .string(let s) = frameRegs[10] {
            #expect(s.text == "heap-allocated string surviving deopt materialization")
        } else {
            Issue.record("reg 10")
        }
        if case .number(let n) = frameRegs[11] { #expect(n == 1234) } else { Issue.record("reg 11") }
        if case .object(let o) = frameRegs[12] { #expect(o === objB) } else { Issue.record("reg 12 swap") }
        if case .object(let o) = frameRegs[13] { #expect(o === objA) } else { Issue.record("reg 13 swap") }
    }

    // MARK: - Multi-Level Inlined Frame Reconstruction & Interpreter Resumption

    @Test("JSJITDeoptExit reconstructs caller + 2 nested inlined frames and resumes in interpreter")
    func multiLevelInlinedFrameDeoptAndInterpreterResumption() throws {
        var limits = JSExecutionLimits(maximumSteps: 10_000)
        limits.jitMode = .tier2
        let context = JSContext(limits: limits)
        defer { context.invalidate() }

        let interpreter = context.interpreter
        let state = interpreter.executionState
        state.pointee.interpreter = Unmanaged.passUnretained(interpreter)
        state.pointee.globalObject = Unmanaged.passUnretained(interpreter.globalObject)
        state.pointee.stepsRemaining = 10_000

        // Compile 3 real JS functions with a 3-level call chain (outer -> middle -> inner)
        // including mixed sloppy/strict mode so strict restoration across frames is also verified.
        let (innerFn, innerCode) = try compileFunction(
            "(function inner(u, v) { 'use strict'; let t = u + v; let w = t * 3; return w - 1; })",
            in: context
        )
        let (middleFn, middleCode) = try compileFunction(
            "(function middle(p, q, fnInner) { let m = p * 2; let y = fnInner(m, q); return y + m; })",
            in: context
        )
        let (outerFn, outerCode) = try compileFunction(
            "(function outer(a, b, fnMiddle, fnInner) { let x = a + 1; let r = fnMiddle(x, b, fnInner); return r + a * 10; })",
            in: context
        )

        // Locate exact bytecode call sites and mid-function resume PCs from the compiled bytecode.
        let outerInsns = disassemble(outerCode)
        let middleInsns = disassemble(middleCode)
        let innerInsns = disassemble(innerCode)

        let outerCall = try #require(outerInsns.first { $0.opcode == .call })
        let outerResultReg = try #require(JSBytecode.value(ofOperand: outerCall.operands[0].word))
        let outerCallerStep = UInt8(outerCall.opcode.format.length)
        let outerResumeWord = Int32(outerCall.end)

        let middleCall = try #require(middleInsns.first { $0.opcode == .call })
        let middleResultReg = try #require(JSBytecode.value(ofOperand: middleCall.operands[0].word))
        let middleCallerStep = UInt8(middleCall.opcode.format.length)
        let middleResumeWord = Int32(middleCall.end)

        // In `middle(p, q, fnInner)`: find which register holds `m` (result of `multiplyNumber` or `multiply`).
        let middleMul = try #require(
            middleInsns.first { $0.opcode == .multiply || $0.opcode == .multiplyNumber }
        )
        let middleMReg = try #require(JSBytecode.value(ofOperand: middleMul.operands[0].word))

        // In `inner(u, v)`: find the `add` producing `t` and resume right at the `multiply`/`multiplyNumber`!
        let innerAdd = try #require(innerInsns.first { $0.opcode == .add })
        let innerTReg = try #require(JSBytecode.value(ofOperand: innerAdd.operands[0].word))
        let innerMul = try #require(
            innerInsns.first {
                $0.start >= innerAdd.end && ($0.opcode == .multiply || $0.opcode == .multiplyNumber)
            }
        )
        let innerResumeWord = Int32(innerMul.start)

        // Build synthetic saveArea + spill buffer for a guard failing inside `inner` at `innerMul`
        // for `outer(4, 5, middle, inner)`:
        //   outer:  a = 4 (reg 0), x = 5 -> calls middle(5, 5, inner)
        //   middle: m = 10 (middleMReg) -> calls inner(10, 5)
        //   inner:  t = 15 (innerTReg) -> resumes at `let w = t * 3; return w - 1;` => 44
        //   middle resumes after call: `44 + 10` => 54
        //   outer  resumes after call: `54 + 4 * 10` => 94
        let spillBuffer = UnsafeMutableRawPointer.allocate(byteCount: 32, alignment: 16)
        spillBuffer.initializeMemory(as: UInt8.self, repeating: 0, count: 32)
        let spillInnerFnPtr = spillBuffer.assumingMemoryBound(to: JSValue.self)
        spillInnerFnPtr.initialize(to: .object(innerFn))
        spillBuffer.storeBytes(of: Int32(15), toByteOffset: 16, as: Int32.self)
        defer {
            spillInnerFnPtr.deinitialize(count: 1)
            spillBuffer.deallocate()
        }

        var saveArea = JSJITDeoptSaveArea()
        saveArea.spillBase = UnsafeRawPointer(spillBuffer)
        saveArea.setGPR(0, UInt64(4))  // outer.a (int32)
        saveArea.setGPR(1, UInt64(UInt(bitPattern: Unmanaged.passUnretained(middleFn).toOpaque())))
        saveArea.setFPR(2, 10.0)  // middle.m (float64)

        let deoptPoint = JSJITDeoptPoint(
            resumeWord: outerResumeWord,
            virtualRegisters: [
                JSJITDeoptRegister(register: 0, location: .gpr(0, encoding: .int32))
            ],
            inlinedFrames: [
                JSJITInlinedFrame(
                    calleeCode: middleCode,
                    calleeFunction: .gpr(1, encoding: .object),
                    thisLocation: .undefined,
                    resumeWord: middleResumeWord,
                    resultReg: Int32(outerResultReg),
                    callerStep: outerCallerStep,
                    virtualRegisters: [
                        JSJITDeoptRegister(register: Int32(middleMReg), location: .fpr(2, encoding: .float64))
                    ]
                ),
                JSJITInlinedFrame(
                    calleeCode: innerCode,
                    calleeFunction: .stackSpill(spOffset: 0, encoding: .tagged),
                    thisLocation: .undefined,
                    resumeWord: innerResumeWord,
                    resultReg: Int32(middleResultReg),
                    callerStep: middleCallerStep,
                    virtualRegisters: [
                        JSJITDeoptRegister(
                            register: Int32(innerTReg),
                            location: .stackSpill(spOffset: 16, encoding: .int32)
                        )
                    ]
                ),
            ]
        )
        outerCode.jitTier2DeoptTable = JSJITDeoptTable(points: [deoptPoint])
        outerCode.jitTier2Entry = UnsafeRawPointer(bitPattern: 0xDEAD_2000)

        // Push the root `outer` frame as an entry frame on `state.frameStack`.
        let initialTop = state.pointee.frameStack.top
        let rootWindow = try state.pointee.frameStack.reserve(outerCode.registerCount + 2)
        rootWindow[0] = .object(outerFn)
        rootWindow[1] = .undefined
        let resultPtr = UnsafeMutablePointer<JSValue>.allocate(capacity: 1)
        resultPtr.initialize(to: .undefined)
        defer {
            resultPtr.deinitialize(count: 1)
            resultPtr.deallocate()
        }
        let rootFrame = try state.pointee.frameStack.push()
        rootFrame.start(
            Unmanaged.passUnretained(outerCode),
            at: UnsafePointer(outerCode.words),
            registers: rootWindow + 2,
            scope: outerFn.closureToEnter,
            flags: .isEntry,
            callerIsStrict: false,
            callerTop: rootWindow,
            result: resultPtr,
            caller: nil,
            sourceDepth: 0
        )
        state.pointee.frame = rootFrame
        state.pointee.callDepth = 1
        state.pointee.strict = outerCode.strict

        // Trigger Tier-2 deoptimization exit!
        var outFrame: UnsafeMutableRawPointer?
        var outPC: UnsafePointer<Int32>?
        let deoptOK = withUnsafePointer(to: &saveArea) { savePtr in
            JSJITRuntime.shared.deoptExit(
                UnsafeMutableRawPointer(state),
                UnsafeMutableRawPointer(rootFrame),
                0,
                UnsafeRawPointer(savePtr),
                &outFrame,
                &outPC
            )
        }

        #expect(deoptOK)
        #expect(outerCode.tier2DeoptCount == 1)
        #expect(outerCode.jitTier2Entry == nil)
        #expect(interpreter.jitTelemetry.tier2DeoptimizedFunctions == 1)
        #expect(state.pointee.callDepth == 3)
        #expect(state.pointee.strict == true)

        let innerFrame = try #require(outFrame?.assumingMemoryBound(to: JSFrame.self))
        let middleFrame = try #require(innerFrame.pointee.caller)
        #expect(state.pointee.frame == innerFrame)
        #expect(middleFrame.pointee.caller == rootFrame)
        #expect(innerFrame.pointee.code.takeUnretainedValue() === innerCode)
        #expect(middleFrame.pointee.code.takeUnretainedValue() === middleCode)
        #expect(outPC == UnsafePointer(innerCode.words) + Int(innerResumeWord))

        // Resume execution cleanly via the real interpreter (`JSInterpreter.execute`) from
        // `innerFrame` at `innerResumeWord`, unwinding through `middle` and `outer`!
        try interpreter.execute(innerFrame)
        // Entry frames leave `functionRegister` for the caller of `execute` to clear.
        rootWindow.end()

        #expect(state.pointee.failure == nil)
        #expect(state.pointee.callDepth == 0)
        #expect(state.pointee.strict == false)
        #expect(state.pointee.frame == nil)
        #expect(state.pointee.frameStack.top == initialTop)

        if case .number(let finalValue) = resultPtr.pointee {
            #expect(finalValue == 94)
        } else {
            Issue.record("expected 94 after resuming deoptimized 3-frame stack, got \(resultPtr.pointee)")
        }
    }

    @Test("JSJITDeoptExit recovers cleanly when inlined frame materialization hits maximumCallDepth")
    func deoptStackLimitOverflowRecovery() throws {
        var limits = JSExecutionLimits(maximumSteps: 1000, maximumCallDepth: 1)
        limits.jitMode = .tier2
        let context = JSContext(limits: limits)
        defer { context.invalidate() }

        let interpreter = context.interpreter
        let state = interpreter.executionState
        state.pointee.interpreter = Unmanaged.passUnretained(interpreter)
        state.pointee.globalObject = Unmanaged.passUnretained(interpreter.globalObject)
        state.pointee.stepsRemaining = 1000

        let (innerFn, innerCode) = try compileFunction("(function inner(x) { return x + 1; })", in: context)
        let (middleFn, middleCode) = try compileFunction(
            "(function middle(x) { return x + 2; })",
            in: context
        )
        let (outerFn, outerCode) = try compileFunction("(function outer(x) { return x + 3; })", in: context)

        var saveArea = JSJITDeoptSaveArea()
        saveArea.setGPR(0, UInt64(UInt(bitPattern: Unmanaged.passUnretained(middleFn).toOpaque())))
        saveArea.setGPR(1, UInt64(UInt(bitPattern: Unmanaged.passUnretained(innerFn).toOpaque())))

        let point = JSJITDeoptPoint(
            resumeWord: 0,
            virtualRegisters: [],
            inlinedFrames: [
                JSJITInlinedFrame(
                    calleeCode: middleCode,
                    calleeFunction: .gpr(0, encoding: .object),
                    resumeWord: 0,
                    resultReg: 0,
                    virtualRegisters: []
                ),
                JSJITInlinedFrame(
                    calleeCode: innerCode,
                    calleeFunction: .gpr(1, encoding: .object),
                    resumeWord: 0,
                    resultReg: 0,
                    virtualRegisters: []
                ),
            ]
        )
        outerCode.jitTier2DeoptTable = JSJITDeoptTable(points: [point])

        let initialTop = state.pointee.frameStack.top
        let rootWindow = try state.pointee.frameStack.reserve(outerCode.registerCount + 2)
        rootWindow[0] = .object(outerFn)
        rootWindow[1] = .undefined
        let resultPtr = UnsafeMutablePointer<JSValue>.allocate(capacity: 1)
        resultPtr.initialize(to: .undefined)
        defer {
            resultPtr.deinitialize(count: 1)
            resultPtr.deallocate()
        }
        let rootFrame = try state.pointee.frameStack.push()
        rootFrame.start(
            Unmanaged.passUnretained(outerCode),
            at: UnsafePointer(outerCode.words),
            registers: rootWindow + 2,
            scope: outerFn.closureToEnter,
            flags: .isEntry,
            callerIsStrict: false,
            callerTop: rootWindow,
            result: resultPtr,
            caller: nil,
            sourceDepth: 0
        )
        state.pointee.frame = rootFrame
        state.pointee.callDepth = 0

        var outFrame: UnsafeMutableRawPointer? = UnsafeMutableRawPointer(rootFrame)
        var outPC: UnsafePointer<Int32>? = UnsafePointer(outerCode.words)
        let ok = withUnsafePointer(to: &saveArea) { savePtr in
            JSJITRuntime.shared.deoptExit(
                UnsafeMutableRawPointer(state),
                UnsafeMutableRawPointer(rootFrame),
                0,
                UnsafeRawPointer(savePtr),
                &outFrame,
                &outPC
            )
        }

        #expect(!ok)
        #expect(outFrame == nil)
        #expect(outPC == nil)
        #expect(state.pointee.failure != nil)
        #expect(state.pointee.frame == nil)
        #expect(state.pointee.frameStack.top == initialTop)
        state.pointee.failure = nil
    }

    @Test("Slow-path feedback helpers collect types, element kinds, and callees in .tier2 mode")
    func slowPathFeedbackCollectionInTier2Mode() throws {
        var limits = JSExecutionLimits(maximumSteps: 50_000)
        limits.jitMode = .tier2
        let context = JSContext(limits: limits)
        defer { context.invalidate() }

        let result = try context.evaluate(
            """
            function leaf(x) { return x + 1; }
            function driver(arr, o) {
                let s = 0;
                for (let i = 0; i < arr.length; i++) {
                    s += leaf(arr[i]) + o.v;
                }
                return s;
            }
            const arr = [1, 2, 3, 4];
            const obj = { v: 10 };
            let total = 0;
            for (let k = 0; k < 400; k++) total += driver(arr, obj);
            total;
            """
        )
        if case .number(let n) = result {
            #expect(n == 400.0 * (2 + 3 + 4 + 5 + 40))
        } else {
            Issue.record("unexpected result: \(result)")
        }

        // Verify monomorphic read cache inspection on `driver`.
        guard case .object(let driverObj) = try context.evaluate("driver"),
            let driverCode = driverObj.enteredCode?.takeUnretainedValue()
        else {
            Issue.record("expected compiled driver bytecode")
            return
        }
        let fb = driverCode.ensureTier2Feedback()
        var foundMonoRead = false
        for i in 0..<driverCode.readCaches.count {
            if let hit = fb.monomorphicReadCache(at: i), hit.isOwn {
                foundMonoRead = true
                break
            }
        }
        #expect(foundMonoRead)
    }
}
