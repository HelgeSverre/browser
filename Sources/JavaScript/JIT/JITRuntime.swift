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
        let sourceDepth: Int
        let strict: Int
        let frameStack: Int
        let bindingEpoch: Int
        let frame: Int
        let interpreter: Int
        let globalObject: Int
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
        let first: Int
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
        let kind: Int
        let kindArray: UInt8
        let kindFunction: UInt8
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
        let isNative: Int
        let nativeDirect: Int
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
        let isCalledPlainlyOnObjects: Int
        let strict: Int
        let callCount: Int
        let jitEntry: Int
        let jitOffsets: Int
        let jitAttempted: Int
        let instanceSize: Int
    }

    struct EnvironmentCacheOffsets: Sendable {
        let fixedStart: Int
        let targetLayout: Int
        let generalLayout: Int
        let generalEpoch: Int
        let distance: Int
        let slot: Int
        let globalPlaceShape: Int
        let globalPlaceSlot: Int
        let globalWritePlaceShape: Int
        let globalWritePlaceSlot: Int
        let isGlobal: Int
    }

    struct ScopeOffsets: Sendable {
        let parentRef: Int
        let layoutID: Int
        let bindingsValues: Int
        let bindingsIsFixed: Int
        let instanceSize: Int
    }

    struct BindingOffsets: Sendable {
        let value: Int
        let flags: Int
        let stride: Int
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
    let environmentCache: EnvironmentCacheOffsets
    let scope: ScopeOffsets
    let binding: BindingOffsets

    static let shared = Self.compute()

    private static func compute() -> JSJITOffsets {
        let state = ExecutionStateOffsets(
            stepsRemaining: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.stepsRemaining)!,
            callDepth: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.callDepth)!,
            sourceDepth: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.sourceDepth)!,
            strict: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.strict)!,
            frameStack: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.frameStack)!,
            bindingEpoch: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.bindingEpoch)!,
            frame: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.frame)!,
            interpreter: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.interpreter)!,
            globalObject: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.globalObject)!,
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
            first: JSReadCache.jitFirstOffset,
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
            kind: objectLayout.kind,
            kindArray: objectLayout.kindArray,
            kindFunction: objectLayout.kindFunction,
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
            isNative: functionLayout.isNative,
            nativeDirect: functionLayout.nativeDirect,
            instanceSize: functionSize
        )

        let bytecode = probeBytecodeOffsets()

        precondition(
            MemoryLayout<JSEnvironmentSite>.offset(of: \.cache)! == 0,
            "JSEnvironmentSite.cache must be at offset 0"
        )
        let envLayout = JSEnvironmentCache.jitLayoutOffsets
        let environmentCache = EnvironmentCacheOffsets(
            fixedStart: envLayout.fixedStart,
            targetLayout: envLayout.targetLayout,
            generalLayout: envLayout.generalLayout,
            generalEpoch: envLayout.generalEpoch,
            distance: envLayout.distance,
            slot: envLayout.slot,
            globalPlaceShape: envLayout.globalPlaceShape,
            globalPlaceSlot: envLayout.globalPlaceSlot,
            globalWritePlaceShape: envLayout.globalWritePlaceShape,
            globalWritePlaceSlot: envLayout.globalWritePlaceSlot,
            isGlobal: envLayout.isGlobal
        )

        let scopeLayout = JSScope.jitFieldOffsets()
        let scope = ScopeOffsets(
            parentRef: scopeLayout.parentRef,
            layoutID: scopeLayout.layoutID,
            bindingsValues: scopeLayout.bindingsValues,
            bindingsIsFixed: scopeLayout.bindingsIsFixed,
            instanceSize: class_getInstanceSize(JSScope.self)
        )

        let binding = BindingOffsets(
            value: MemoryLayout<JSScope.Binding>.offset(of: \.value)!,
            flags: MemoryLayout<JSScope.Binding>.offset(of: \.flags)!,
            stride: MemoryLayout<JSScope.Binding>.stride
        )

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
            bytecode: bytecode,
            environmentCache: environmentCache,
            scope: scope,
            binding: binding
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
        let isCalledPlainlyOnObjectsOffset = withUnsafeMutablePointer(
            to: &varSample.isCalledPlainlyOnObjects
        ) {
            UnsafeRawPointer($0) - varBase
        }
        let callCountOffset = withUnsafeMutablePointer(to: &varSample.callCount) {
            UnsafeRawPointer($0) - varBase
        }
        let jitEntryOffset = withUnsafeMutablePointer(to: &varSample.jitEntry) {
            UnsafeRawPointer($0) - varBase
        }
        let jitOffsetsOffset = withUnsafeMutablePointer(to: &varSample.jitOffsets) {
            UnsafeRawPointer($0) - varBase
        }
        let jitAttemptedOffset = withUnsafeMutablePointer(to: &varSample.jitAttempted) {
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
            isCalledPlainlyOnObjects: isCalledPlainlyOnObjectsOffset,
            strict: strictOffset,
            callCount: callCountOffset,
            jitEntry: jitEntryOffset,
            jitOffsets: jitOffsetsOffset,
            jitAttempted: jitAttemptedOffset,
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

/// ARC-safe object/non-plain value copy (`*dst = *src`) matching `runCopy`/`runCopyObject`/
/// `runCopyOverObject`, preserving byte 15 of `dst` (safe for `JSScope.Binding.valueStorage`).
typealias JSJITCopyValueFn =
    @convention(c) (
        _ dst: UnsafeMutableRawPointer,
        _ src: UnsafeRawPointer
    ) -> Void

/// Direct loop-budget poll helper called when `remaining & 63 < steps`.
/// Returns `true` to jump directly to the loop target, or `false` on error/interruption with
/// `outFrame`/`outPC` populated (`non-nil` if caught by a JS handler, `nil` if uncaught).
typealias JSJITChargeLoopFn =
    @convention(c) (
        _ state: UnsafeMutableRawPointer,
        _ frame: UnsafeMutableRawPointer,
        _ pc: UnsafePointer<Int32>,
        _ steps: Int,
        _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
        _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
    ) -> Bool

/// Direct built-in call helper invoking `callDirectly` for `call`/`callMethod`/`callNamed`.
/// Returns `true` if the direct built-in succeeded in-place, or `false` to fall back to `performOne`.
typealias JSJITCallDirectFn =
    @convention(c) (
        _ state: UnsafeMutableRawPointer,
        _ pc: UnsafePointer<Int32>,
        _ registers: UnsafeMutableRawPointer
    ) -> Bool

/// Ends a non-plain register value in-place (setting it to `undefined`) without leaving JIT.
typealias JSJITClearValueFn =
    @convention(c) (
        _ target: UnsafeMutableRawPointer
    ) -> Void

/// Ends a non-plain `result` and all non-plain registers in `regs ..< regs + count` except `skip`
/// (setting them to `undefined`). Used by JIT `return` when a frame or call-window result holds objects.
typealias JSJITClearFrameRegistersFn =
    @convention(c) (
        _ regs: UnsafeMutableRawPointer,
        _ count: Int,
        _ skip: UnsafeRawPointer,
        _ result: UnsafeMutableRawPointer
    ) -> Void

/// Tier-up helper: bumps `code.callCount` and compiles `code` once `callCount >= jitThreshold`.
/// Returns the compiled ARM64 entry pointer, or `nil` if cold or compilation failed.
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
    var copyValueSlow: JSJITCopyValueFn
    var chargeLoop: JSJITChargeLoopFn
    var callDirect: JSJITCallDirectFn
    var clearValue: JSJITClearValueFn
    var clearFrameRegisters: JSJITClearFrameRegistersFn

    static let shared = JSJITRuntime(
        performOne: jsJITPerformOne,
        chargeSteps: jsJITChargeSteps,
        compileIfHot: jsJITCompileIfHot,
        copyValueSlow: jsJITCopyValueSlow,
        chargeLoop: jsJITChargeLoop,
        callDirect: jsJITCallDirect,
        clearValue: jsJITClearValue,
        clearFrameRegisters: jsJITClearFrameRegisters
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
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let code = Unmanaged<JSBytecode>.fromOpaque(rawCode).takeUnretainedValue()
    if let entry = code.jitEntry { return entry }
    guard !code.jitAttempted else { return nil }
    let threshold = state.pointee.jitThreshold
    guard threshold != .max else { return nil }
    let next = code.callCount &+ 1
    code.callCount = next
    guard next >= threshold else { return nil }
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped
    return interpreter._withUnsafeGuaranteedRef { $0.compileForJIT(code) }
}

private func jsJITCopyValueSlow(
    _ rawDst: UnsafeMutableRawPointer,
    _ rawSrc: UnsafeRawPointer
) {
    let target = rawDst.assumingMemoryBound(to: JSValue.self)
    let source = rawSrc.assumingMemoryBound(to: JSValue.self)
    if target.words.pointee.isSame(as: source.words.pointee) {
        return
    }
    if source.isPlain || source.isObject, target.isPlain || target.isObject {
        if source.isObject { _ = source.knownObject.retain() }
        if target.isObject {
            let old = target.knownObject
            target.words.pointee = source.words.pointee
            releaseOrRecycle(old)
        } else {
            target.words.pointee = source.words.pointee
        }
    } else if source.words.pointee.isReferenceFree, target.words.pointee.isReferenceFree {
        target.words.pointee = source.words.pointee
    } else {
        target.store(source.pointee)
    }
}

private func jsJITChargeLoop(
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
        try interpreter._withUnsafeGuaranteedRef { vm in
            _ = vm.begin(frame, pc)
            try vm.step(count: steps)
        }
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
        return false
    }
}

private func jsJITCallDirect(
    _ rawState: UnsafeMutableRawPointer,
    _ pc: UnsafePointer<Int32>,
    _ registers: UnsafeMutableRawPointer
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let window = pc.register(2, registers)
    guard window.isObject,
        let direct = window.knownObject._withUnsafeGuaranteedRef({ $0.directBody })
    else { return false }
    return callDirectly(direct, state, pc, registers)
}

private func jsJITClearValue(_ rawTarget: UnsafeMutableRawPointer) {
    rawTarget.assumingMemoryBound(to: JSValue.self).end()
}

private func jsJITClearFrameRegisters(
    _ rawRegs: UnsafeMutableRawPointer,
    _ count: Int,
    _ rawSkip: UnsafeRawPointer,
    _ rawResult: UnsafeMutableRawPointer
) {
    let regs = rawRegs.assumingMemoryBound(to: JSValue.self)
    let skip = UnsafeMutableRawPointer(mutating: rawSkip).assumingMemoryBound(to: JSValue.self)
    let result = rawResult.assumingMemoryBound(to: JSValue.self)
    if !result.isPlain { result.end() }
    for index in 0..<count {
        let reg = regs + index
        if reg != skip, !reg.isPlain {
            reg.end()
        }
    }
}
