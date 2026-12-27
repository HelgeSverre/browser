import ObjectiveC

/// Startup-computed, runtime-verified byte offsets for the ARM64 baseline JIT.
///
/// Struct offsets come directly from `MemoryLayout.offset(of:)` (or pointer deltas for `~Copyable`
/// types). Class stored-property offsets are probed on live instances (`withUnsafeMutablePointer`
/// for mutable fields, differential two-instance byte scans for immutable `let` fields) and
/// cross-checked against alignment, instance size, and non-overlap invariants.
struct JSJITOffsets: Sendable {
    struct ExecutionStateOffsets: Sendable {
        let stepsRemaining: Int
        let callDepth: Int
        let strict: Int
        let frameStack: Int
        let frame: Int
        let maximumCallDepth: Int
        let failure: Int
        let jitThreshold: Int
    }

    struct FrameOffsets: Sendable {
        let registers: Int
        let scope: Int
        let instruction: Int
        let scopeDepth: Int
        let flags: Int
        let callerIsStrict: Int
        let callerStep: Int
        let callerTop: Int
        let result: Int
        let code: Int
        let caller: Int
        let sourceDepth: Int
        let stride: Int
    }

    struct FrameStackOffsets: Sendable {
        let registersTop: Int
        let registersEnd: Int
        let framesTop: Int
        let framesEnd: Int
    }

    struct ValueWordsOffsets: Sendable {
        let payload: Int
        let upper: Int
        let high: Int
        let tag: Int
        let stride: Int
    }

    struct ReadCacheOffsets: Sendable {
        let ownShape: Int
        let ownSlot: Int
        let stride: Int
        let entryReceiver: Int
        let entrySlot: Int
        let entryHops: Int
        let entryKind: Int
        let entryDepth: Int
        let entryStride: Int
    }

    struct WriteCacheOffsets: Sendable {
        let ownShape: Int
        let ownSlot: Int
        let stride: Int
        let entryNext: Int
        let entryGeneration: Int
        let entryReceiver: Int
        let entrySlot: Int
        let entryHops: Int
        let entryKind: Int
        let entryDepth: Int
        let entryEndsChain: Int
        let entryStride: Int
    }

    struct DenseElementsOffsets: Sendable {
        let storage: Int
        let storedLength: Int
        let headerCount: Int
        let headerVacant: Int
        let headerCapacity: Int
        let headerSizeClass: Int
    }

    struct ObjectOffsets: Sendable {
        let shapeID: Int
        let slots: Int
        let elements: Int
        let flags: Int
        let prototypeRef: Int
        let instanceSize: Int
    }

    struct FunctionOffsets: Sendable {
        let code: Int
        let closureRef: Int
        let instanceSize: Int
    }

    struct BytecodeOffsets: Sendable {
        let words: Int
        let constants: Int
        let readCaches: Int
        let writeCaches: Int
        let variables: Int
        let registerCount: Int
        let parameterCount: Int
        let entrySteps: Int
        let isCalledPlainly: Int
        let strict: Int
        let callCount: Int
        let jitEntry: Int
        let instanceSize: Int
    }

    let executionState: ExecutionStateOffsets
    let frame: FrameOffsets
    let frameStack: FrameStackOffsets
    let valueWords: ValueWordsOffsets
    let readCache: ReadCacheOffsets
    let writeCache: WriteCacheOffsets
    let denseElements: DenseElementsOffsets
    let object: ObjectOffsets
    let function: FunctionOffsets
    let bytecode: BytecodeOffsets

    static let shared = Self.compute()

    private static func compute() -> JSJITOffsets {
        let state = ExecutionStateOffsets(
            stepsRemaining: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.stepsRemaining)!,
            callDepth: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.callDepth)!,
            strict: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.strict)!,
            frameStack: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.frameStack)!,
            frame: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.frame)!,
            maximumCallDepth: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.maximumCallDepth)!,
            failure: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.failure)!,
            jitThreshold: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.jitThreshold)!
        )

        let frame = FrameOffsets(
            registers: MemoryLayout<JSFrame>.offset(of: \.registers)!,
            scope: MemoryLayout<JSFrame>.offset(of: \.scope)!,
            instruction: MemoryLayout<JSFrame>.offset(of: \.instruction)!,
            scopeDepth: MemoryLayout<JSFrame>.offset(of: \.scopeDepth)!,
            flags: MemoryLayout<JSFrame>.offset(of: \.flags)!,
            callerIsStrict: MemoryLayout<JSFrame>.offset(of: \.callerIsStrict)!,
            callerStep: MemoryLayout<JSFrame>.offset(of: \.callerStep)!,
            callerTop: MemoryLayout<JSFrame>.offset(of: \.callerTop)!,
            result: MemoryLayout<JSFrame>.offset(of: \.result)!,
            code: MemoryLayout<JSFrame>.offset(of: \.code)!,
            caller: MemoryLayout<JSFrame>.offset(of: \.caller)!,
            sourceDepth: MemoryLayout<JSFrame>.offset(of: \.sourceDepth)!,
            stride: MemoryLayout<JSFrame>.stride
        )

        let frameStackLayout = JSFrameStack.jitLayoutOffsets
        let frameStack = FrameStackOffsets(
            registersTop: frameStackLayout.registersTop,
            registersEnd: frameStackLayout.registersEnd,
            framesTop: frameStackLayout.framesTop,
            framesEnd: frameStackLayout.framesEnd
        )

        let valueWords = ValueWordsOffsets(
            payload: MemoryLayout<JSValueWords>.offset(of: \.payload)!,
            upper: MemoryLayout<JSValueWords>.offset(of: \.upper)!,
            high: MemoryLayout<JSValueWords>.offset(of: \.high)!,
            tag: MemoryLayout<JSValueWords>.offset(of: \.tag)!,
            stride: MemoryLayout<JSValue>.stride
        )

        let readCache = ReadCacheOffsets(
            ownShape: MemoryLayout<JSReadCache>.offset(of: \.ownShape)!,
            ownSlot: MemoryLayout<JSReadCache>.offset(of: \.ownSlot)!,
            stride: MemoryLayout<JSReadCache>.stride,
            entryReceiver: MemoryLayout<JSReadEntry>.offset(of: \.receiver)!,
            entrySlot: MemoryLayout<JSReadEntry>.offset(of: \.slot)!,
            entryHops: MemoryLayout<JSReadEntry>.offset(of: \.hops)!,
            entryKind: MemoryLayout<JSReadEntry>.offset(of: \.kind)!,
            entryDepth: MemoryLayout<JSReadEntry>.offset(of: \.depth)!,
            entryStride: MemoryLayout<JSReadEntry>.stride
        )

        let writeCache = WriteCacheOffsets(
            ownShape: MemoryLayout<JSWriteCache>.offset(of: \.ownShape)!,
            ownSlot: MemoryLayout<JSWriteCache>.offset(of: \.ownSlot)!,
            stride: MemoryLayout<JSWriteCache>.stride,
            entryNext: MemoryLayout<JSWriteEntry>.offset(of: \.next)!,
            entryGeneration: MemoryLayout<JSWriteEntry>.offset(of: \.generation)!,
            entryReceiver: MemoryLayout<JSWriteEntry>.offset(of: \.receiver)!,
            entrySlot: MemoryLayout<JSWriteEntry>.offset(of: \.slot)!,
            entryHops: MemoryLayout<JSWriteEntry>.offset(of: \.hops)!,
            entryKind: MemoryLayout<JSWriteEntry>.offset(of: \.kind)!,
            entryDepth: MemoryLayout<JSWriteEntry>.offset(of: \.depth)!,
            entryEndsChain: MemoryLayout<JSWriteEntry>.offset(of: \.endsChain)!,
            entryStride: MemoryLayout<JSWriteEntry>.stride
        )

        let denseLayout = JSDenseElements.jitLayoutOffsets
        let denseElements = DenseElementsOffsets(
            storage: denseLayout.storage,
            storedLength: denseLayout.storedLength,
            headerCount: denseLayout.headerCount,
            headerVacant: denseLayout.headerVacant,
            headerCapacity: denseLayout.headerCapacity,
            headerSizeClass: denseLayout.headerSizeClass
        )

        let objectLayout = JSObject.jitFieldOffsets()
        let objectSize = class_getInstanceSize(JSObject.self)
        let object = ObjectOffsets(
            shapeID: objectLayout.shapeID,
            slots: objectLayout.slots,
            elements: objectLayout.elements,
            flags: objectLayout.flags,
            prototypeRef: objectLayout.prototypeRef,
            instanceSize: objectSize
        )

        let functionLayout = JSFunction.jitFunctionFieldOffsets()
        let functionSize = class_getInstanceSize(JSFunction.self)
        let function = FunctionOffsets(
            code: functionLayout.code,
            closureRef: functionLayout.closureRef,
            instanceSize: functionSize
        )

        let bytecode = probeBytecodeOffsets()

        return JSJITOffsets(
            executionState: state,
            frame: frame,
            frameStack: frameStack,
            valueWords: valueWords,
            readCache: readCache,
            writeCache: writeCache,
            denseElements: denseElements,
            object: object,
            function: function,
            bytecode: bytecode
        )
    }

    /// Probes every stored `JSBytecode` offset on live instances without assuming field order.
    private static func probeBytecodeOffsets() -> BytecodeOffsets {
        let size = class_getInstanceSize(JSBytecode.self)
        let headerSize = 16

        func makeSample(
            strict: Bool = false,
            needsReceiver: Bool = false,
            registerCount: Int = 1,
            parameterCount: Int = 1,
            entrySteps: Int = 1,
            readCacheCount: Int = 0,
            writeCacheCount: Int = 0,
            variables: [JSEnvironmentSite] = []
        ) -> JSBytecode {
            var tables = JSCodeTables()
            tables.readCacheCount = readCacheCount
            tables.writeCacheCount = writeCacheCount
            tables.variables = variables
            return JSBytecode(
                name: nil,
                strict: strict,
                referrer: nil,
                words: [0],
                constants: [.undefined],
                tables: tables,
                registerCount: registerCount,
                parameterCount: parameterCount,
                needsReceiver: needsReceiver,
                entry: JSBytecodeEntry(isCallable: true),
                entrySteps: entrySteps
            )
        }

        func diffBytes(_ lhs: JSBytecode, _ rhs: JSBytecode, ignoring: Set<Int> = []) -> Set<Int> {
            let leftBase = Unmanaged.passUnretained(lhs).toOpaque()
            let rightBase = Unmanaged.passUnretained(rhs).toOpaque()
            var changed = Set<Int>()
            for offset in headerSize..<size where !ignoring.contains(offset) {
                if leftBase.load(fromByteOffset: offset, as: UInt8.self)
                    != rightBase.load(fromByteOffset: offset, as: UInt8.self)
                {
                    changed.insert(offset)
                }
            }
            return changed
        }

        // Any aligned 8-byte slot that differs between two identical instances holds a fresh heap
        // pointer (such as `words`, `constants`, or `sites`). Mark every byte in those slots volatile.
        let volatileSlots = diffBytes(makeSample(), makeSample()).union(diffBytes(makeSample(), makeSample()))
        var volatileBytes = Set<Int>()
        for byte in volatileSlots {
            let slotStart = (byte / 8) * 8
            for offset in slotStart..<min(slotStart + 8, size) {
                volatileBytes.insert(offset)
            }
        }

        func uniquePointerOffset(in object: JSBytecode, matching pointer: UnsafeRawPointer) -> Int {
            let base = Unmanaged.passUnretained(object).toOpaque()
            let target = UInt(bitPattern: pointer)
            let alignment = MemoryLayout<UnsafeRawPointer>.alignment
            let width = MemoryLayout<UnsafeRawPointer>.size
            var matches: [Int] = []
            var offset = (headerSize + alignment - 1) & ~(alignment - 1)
            while offset + width <= size {
                if base.load(fromByteOffset: offset, as: UInt.self) == target {
                    matches.append(offset)
                }
                offset += alignment
            }
            precondition(matches.count == 1, "expected unique pointer offset, found \(matches)")
            return matches[0]
        }

        func uniqueIntOffset(lhs: JSBytecode, rhs: JSBytecode, expectedLHS: Int, expectedRHS: Int) -> Int {
            let changed = diffBytes(lhs, rhs, ignoring: volatileBytes)
            precondition(!changed.isEmpty, "expected differing bytes for Int field")
            let alignment = MemoryLayout<Int>.alignment
            let leftBase = Unmanaged.passUnretained(lhs).toOpaque()
            let rightBase = Unmanaged.passUnretained(rhs).toOpaque()
            let candidates = Set(changed.map { ($0 / alignment) * alignment }).filter { offset in
                offset + MemoryLayout<Int>.size <= size
                    && leftBase.load(fromByteOffset: offset, as: Int.self) == expectedLHS
                    && rightBase.load(fromByteOffset: offset, as: Int.self) == expectedRHS
            }
            precondition(candidates.count == 1, "expected single aligned Int slot, found \(candidates)")
            return candidates.first!
        }

        let dummySite = JSEnvironmentSite(
            cache: JSEnvironmentCache(PackedASCII()),
            identifier: JSIdentifier("probe")
        )
        let pointerSample = makeSample(
            readCacheCount: 1,
            writeCacheCount: 1,
            variables: [dummySite]
        )
        let wordsOffset = uniquePointerOffset(
            in: pointerSample,
            matching: UnsafeRawPointer(pointerSample.words)
        )
        let constantsOffset = uniquePointerOffset(
            in: pointerSample,
            matching: UnsafeRawPointer(pointerSample.constants)
        )
        let readCachesOffset = uniquePointerOffset(
            in: pointerSample,
            matching: UnsafeRawPointer(pointerSample.readCaches.start)
        )
        let writeCachesOffset = uniquePointerOffset(
            in: pointerSample,
            matching: UnsafeRawPointer(pointerSample.writeCaches.start)
        )
        let variablesOffset = uniquePointerOffset(
            in: pointerSample,
            matching: UnsafeRawPointer(pointerSample.variables.start)
        )

        let regA = 0x0011_2233_4455_6677
        let regB = 0x0066_5544_3322_1108
        let registerCountOffset = uniqueIntOffset(
            lhs: makeSample(registerCount: regA),
            rhs: makeSample(registerCount: regB),
            expectedLHS: regA,
            expectedRHS: regB
        )
        let paramA = 0x0012_3456_789A_BCDE
        let paramB = 0x0065_4321_FEDC_BA98
        let parameterCountOffset = uniqueIntOffset(
            lhs: makeSample(parameterCount: paramA),
            rhs: makeSample(parameterCount: paramB),
            expectedLHS: paramA,
            expectedRHS: paramB
        )
        let stepsA = 0x000F_1E2D_3C4B_5A69
        let stepsB = 0x0078_695A_4B3C_2D1E
        let entryStepsOffset = uniqueIntOffset(
            lhs: makeSample(entrySteps: stepsA),
            rhs: makeSample(entrySteps: stepsB),
            expectedLHS: stepsA,
            expectedRHS: stepsB
        )

        // Isolate `strict` and `isCalledPlainly` using the exact init invariant:
        // `isCalledPlainly == isCalledPlainlyOnObjects && (strict || !needsReceiver)`.
        let sFalseNFalse = makeSample(strict: false, needsReceiver: false)
        let sTrueNFalse = makeSample(strict: true, needsReceiver: false)
        let sTrueNTrue = makeSample(strict: true, needsReceiver: true)
        let sFalseNTrue = makeSample(strict: false, needsReceiver: true)

        let strictDiff = diffBytes(sFalseNFalse, sTrueNFalse, ignoring: volatileBytes)
        precondition(strictDiff.count == 1, "expected unique byte for strict, found \(strictDiff)")
        let strictOffset = strictDiff.first!

        let needsReceiverDiff = diffBytes(sTrueNFalse, sTrueNTrue, ignoring: volatileBytes)
        precondition(
            needsReceiverDiff.count == 1,
            "expected unique byte for needsReceiver, found \(needsReceiverDiff)"
        )
        let plainDiff = diffBytes(sTrueNTrue, sFalseNTrue, ignoring: volatileBytes).subtracting(strictDiff)
        precondition(plainDiff.count == 1, "expected unique byte for isCalledPlainly, found \(plainDiff)")
        let isCalledPlainlyOffset = plainDiff.first!

        let varSample = makeSample()
        let varBase = UnsafeRawPointer(Unmanaged.passUnretained(varSample).toOpaque())
        let callCountOffset = withUnsafeMutablePointer(to: &varSample.callCount) {
            UnsafeRawPointer($0) - varBase
        }
        let jitEntryOffset = withUnsafeMutablePointer(to: &varSample.jitEntry) {
            UnsafeRawPointer($0) - varBase
        }

        return BytecodeOffsets(
            words: wordsOffset,
            constants: constantsOffset,
            readCaches: readCachesOffset,
            writeCaches: writeCachesOffset,
            variables: variablesOffset,
            registerCount: registerCountOffset,
            parameterCount: parameterCountOffset,
            entrySteps: entryStepsOffset,
            isCalledPlainly: isCalledPlainlyOffset,
            strict: strictOffset,
            callCount: callCountOffset,
            jitEntry: jitEntryOffset,
            instanceSize: size
        )
    }
}

/// Executes one bytecode instruction at `(frame, pc)` with full error recovery.
/// Writes the next frame and instruction pointer to `outFrame`/`outPC` and returns `true`
/// if execution continues in bytecode, or `false` if the entry frame returned or failed
/// (with any unhandled error stored in `ExecutionState.failure`).
typealias JSJITPerformOneFn =
    @convention(c) (
        _ state: UnsafeMutableRawPointer,
        _ frame: UnsafeMutableRawPointer,
        _ pc: UnsafePointer<Int32>,
        _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
        _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
    ) -> Bool

/// Charges `steps` against the execution budget and handles step exhaustion, stack checks,
/// interruption requests, and cycle collection. Returns `true` to continue executing.
typealias JSJITChargeStepsFn =
    @convention(c) (
        _ state: UnsafeMutableRawPointer,
        _ frame: UnsafeMutableRawPointer,
        _ pc: UnsafePointer<Int32>,
        _ steps: Int,
        _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
        _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
    ) -> Bool

/// Placeholder tier-up hook for Phase B2. Returns a compiled ARM64 entry pointer, or nil.
typealias JSJITCompileIfHotFn =
    @convention(c) (
        _ state: UnsafeMutableRawPointer,
        _ code: UnsafeMutableRawPointer
    ) -> UnsafeRawPointer?

/// Entry signature of baseline-compiled ARM64 functions.
///
/// Jumps straight to `targetAddr` (either function entry or a mid-function bytecode boundary for
/// resume / OSR) after saving callee-saved registers and loading the pinned JIT frame registers.
/// Returns `true` if bytecode execution should continue at `(outFrame, outPC)`, or `false` if
/// the entry frame returned or terminated with an unhandled error in `ExecutionState.failure`.
typealias JSJITTrampoline =
    @convention(c) (
        _ state: UnsafeMutableRawPointer,
        _ frame: UnsafeMutableRawPointer,
        _ targetAddr: UnsafeRawPointer,
        _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
        _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>,
        _ runtime: UnsafeRawPointer
    ) -> Bool

/// C-ABI table of runtime helper callbacks exposed to compiled ARM64 code.
struct JSJITRuntime: Sendable {
    var performOne: JSJITPerformOneFn
    var chargeSteps: JSJITChargeStepsFn
    var compileIfHot: JSJITCompileIfHotFn

    static let shared = JSJITRuntime(
        performOne: jsJITPerformOne,
        chargeSteps: jsJITChargeSteps,
        compileIfHot: jsJITCompileIfHot
    )

    /// Stable heap-allocated pointer to `JSJITRuntime.shared` passed in `x5`/`x28` to compiled code.
    nonisolated(unsafe) static let sharedPointer: UnsafeRawPointer = {
        let pointer = UnsafeMutablePointer<JSJITRuntime>.allocate(capacity: 1)
        pointer.initialize(to: shared)
        return UnsafeRawPointer(pointer)
    }()
}

private func jsJITPerformOne(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ pc: UnsafePointer<Int32>,
    _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
    _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped
    var target: JSFramePointer?
    var nextPC = pc
    do {
        (target, nextPC) = try interpreter._withUnsafeGuaranteedRef { try $0.perform(pc, frame) }
    } catch {
        target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame, pc) }
        if let target { nextPC = target.pointee.instruction.unsafelyUnwrapped }
    }
    guard let target else {
        outFrame.pointee = nil
        outPC.pointee = nil
        return false
    }
    outFrame.pointee = UnsafeMutableRawPointer(target)
    outPC.pointee = nextPC
    return true
}

private func jsJITChargeSteps(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ pc: UnsafePointer<Int32>,
    _ steps: Int,
    _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
    _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped
    do {
        try interpreter._withUnsafeGuaranteedRef { try $0.charge(steps) }
        outFrame.pointee = UnsafeMutableRawPointer(frame)
        outPC.pointee = pc
        return true
    } catch {
        let target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame, pc) }
        guard let target else {
            outFrame.pointee = nil
            outPC.pointee = nil
            return false
        }
        outFrame.pointee = UnsafeMutableRawPointer(target)
        outPC.pointee = target.pointee.instruction
        return true
    }
}

private func jsJITCompileIfHot(
    _ rawState: UnsafeMutableRawPointer,
    _ rawCode: UnsafeMutableRawPointer
) -> UnsafeRawPointer? {
    _ = rawState
    _ = rawCode
    return nil
}
