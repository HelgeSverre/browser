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
            failure: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.failure)!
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
        (target, nextPC) = try interpreter._withUnsafeGuaranteedRef { try $0.performOne(pc, frame) }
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

extension JSInterpreter {
    /// Carries out exactly one bytecode instruction at `pc` in `frame`.
    /// Mirrors `Execute.swift`'s `fileprivate func perform(_:_:)` so Phase B1b requires zero edits
    /// to `Execute.swift`. Returns `(nextFrame, nextPC)`, or `(nil, _)` when the entry frame exits.
    func performOne(_ pc: UnsafePointer<Int32>, _ frame: JSFramePointer) throws -> (
        JSFramePointer?, UnsafePointer<Int32>
    ) {
        let opcode = unsafeBitCast(UInt8(truncatingIfNeeded: pc.pointee), to: JSOpcode.self)
        var length = 0
        switch opcode {
        // MARK: Moves
        case .loadConstant:
            register(1, frame, pc).store(rightOperand(2, isNumber: true, frame, pc).pointee)
            length = 3
        case .loadUndefined:
            register(1, frame, pc).store(.undefined)
            length = 2
        case .loadNull:
            register(1, frame, pc).store(.null)
            length = 2
        case .loadTrue:
            register(1, frame, pc).store(.boolean(true))
            length = 2
        case .loadFalse:
            register(1, frame, pc).store(.boolean(false))
            length = 2
        case .move:
            register(1, frame, pc).store(register(2, frame, pc).pointee)
            length = 3
        case .throwUninitialized, .throwConstantAssignment, .throwReferenceError:
            try throwNameError(frame, pc)

        // MARK: Operators
        case .add, .subtract, .multiply, .divide, .remainder, .bitwiseAnd, .bitwiseOr, .bitwiseXor,
            .leftShift,
            .rightShift, .unsignedRightShift, .power, .instanceOf, .isIn, .addNumber, .subtractNumber,
            .multiplyNumber, .divideNumber, .remainderNumber, .bitwiseAndNumber, .bitwiseOrNumber,
            .bitwiseXorNumber, .leftShiftNumber, .rightShiftNumber, .unsignedRightShiftNumber, .looselyEqual,
            .looselyNotEqual:
            try applyBinary(frame, pc)
            length = 4
        case .negate, .bitwiseNot, .typeOf, .toNumber, .toNumeric:
            try applyUnary(frame, pc)
            length = 3
        case .not:
            register(1, frame, pc).store(.boolean(!JSInterpreter.toBoolean(register(2, frame, pc).pointee)))
            length = 3
        case .increment, .decrement:
            try updateRegister(frame, pc)
            length = 2
        case .postIncrement, .postDecrement:
            try updateRegister(frame, pc)
            length = 3
        case .less, .greater, .lessOrEqual, .greaterOrEqual:
            register(1, frame, pc).store(.boolean(try compareValues(frame, pc)))
            length = 4
        case .strictlyEqual, .strictlyNotEqual:
            let isEqual = JSInterpreter.isStrictlyEqual(
                register(2, frame, pc).pointee,
                register(3, frame, pc).pointee
            )
            register(1, frame, pc).store(.boolean(isEqual == (opcode == .strictlyEqual)))
            length = 4

        // MARK: Branches
        case .jump: length = Int(pc[1])
        case .jumpIfTrue, .jumpIfFalse:
            let isTrue = JSInterpreter.toBoolean(register(1, frame, pc).pointee)
            length = isTrue == (opcode == .jumpIfTrue) ? Int(pc[2]) : 3
        case .jumpIfNullish, .jumpIfNotNullish:
            let isNullish = JSInterpreter.isNullish(register(1, frame, pc).pointee)
            length = isNullish == (opcode == .jumpIfNullish) ? Int(pc[2]) : 3
        case .jumpIfLess, .jumpIfGreater, .jumpIfLessOrEqual, .jumpIfGreaterOrEqual, .jumpIfLessNumber,
            .jumpIfGreaterNumber, .jumpIfLessOrEqualNumber, .jumpIfGreaterOrEqualNumber:
            length = try compareValues(frame, pc) ? Int(pc[3]) : 4
        case .jumpIfNotLess, .jumpIfNotGreater, .jumpIfNotLessOrEqual, .jumpIfNotGreaterOrEqual,
            .jumpIfNotLessNumber, .jumpIfNotGreaterNumber, .jumpIfNotLessOrEqualNumber,
            .jumpIfNotGreaterOrEqualNumber:
            length = try compareValues(frame, pc) ? 4 : Int(pc[3])
        case .jumpIfStrictlyEqual, .jumpIfStrictlyNotEqual:
            let isEqual = JSInterpreter.isStrictlyEqual(
                register(1, frame, pc).pointee,
                register(2, frame, pc).pointee
            )
            length = isEqual == (opcode == .jumpIfStrictlyEqual) ? Int(pc[3]) : 4
        case .jumpIfStrictlyEqualNumber, .jumpIfStrictlyNotEqualNumber:
            let isEqual = JSInterpreter.isStrictlyEqual(
                register(1, frame, pc).pointee,
                rightOperand(2, isNumber: true, frame, pc).pointee
            )
            length = isEqual == (opcode == .jumpIfStrictlyEqualNumber) ? Int(pc[3]) : 4
        case .jumpIfNotUndefined:
            if case .undefined = register(1, frame, pc).pointee { length = 3 } else { length = Int(pc[2]) }
        case .switchInteger, .switchNumber:
            length = pc.switchDistance(
                register(1, frame, pc),
                UnsafePointer(bytecode(of: frame).jumpTables.start)
            )
        case .loop:
            try chargeLoop(frame, pc)
            length = Int(pc[1])

        // MARK: Variables
        case .getVariable:
            try getVariable(frame, pc)
            length = 3
        case .getCallVariable:
            try getCallVariable(frame, pc)
            length = 4
        case .typeOfVariable:
            try typeOfVariable(frame, pc)
            length = 3
        case .setVariable:
            try setVariable(frame, pc)
            length = 3
        case .resolveVariable:
            try resolveVariable(frame, pc)
            length = 3
        case .resolveAndGetVariable:
            try resolveAndGetVariable(frame, pc)
            length = 4
        case .setResolvedVariable:
            try setResolvedVariable(frame, pc)
            length = 4
        case .initializeVariable:
            try initializeVariable(frame, pc)
            length = 3
        case .incrementVariable, .postIncrementVariable, .decrementVariable, .postDecrementVariable:
            try updateVariable(frame, pc)
            length = 3
        case .hoistFunction:
            try hoistFunction(frame, pc)
            length = 3
        case .hoistGlobalFunction:
            try hoistGlobalFunction(frame, pc)
            length = 3
        case .deleteVariable:
            try deleteVariable(frame, pc)
            length = 3
        case .getOuterThis, .getOuterNewTarget, .importMeta:
            try getOuterValue(frame, pc)
            length = 2

        // MARK: Environment records
        case .pushScope:
            try pushScope(frame, pc)
            length = 2
        case .pushWith:
            try pushWith(frame, pc)
            length = 2
        case .popScope:
            try popScope(frame)
            length = 1
        case .copyScope:
            try copyScope(frame)
            length = 1

        // MARK: Members
        case .getNamed:
            try getNamed(frame, pc)
            length = 5
        case .getLength:
            try getLength(frame, pc)
            length = 5
        case .setNamed:
            try setNamed(frame, pc)
            length = 5
        case .getElement:
            try getElement(frame, pc)
            length = 4
        case .setElement:
            try setElement(frame, pc)
            length = 4
        case .getPrivate:
            try getPrivate(frame, pc)
            length = 4
        case .setPrivate:
            try setPrivate(frame, pc)
            length = 4
        case .hasPrivate:
            try hasPrivate(frame, pc)
            length = 4
        case .beginClass:
            try beginClass(frame, pc)
            length = 4
        case .classKey:
            try classKey(frame, pc)
            length = 4
        case .finishClass:
            try finishClass(frame, pc)
            length = 5
        case .setStrict:
            strict = pc[1] != 0
            length = 2
        case .getSuperBase:
            try getSuperBase(frame, pc)
            length = 2
        case .getSuperConstructor:
            try getSuperConstructor(frame, pc)
            length = 2
        case .bindThis, .bindOuterThis:
            try bindThis(frame, pc)
            length = 2
        case .checkThis:
            try checkThis(frame, pc)
            length = 1
        case .getSuperNamed:
            try getSuperNamed(frame, pc)
            length = 6
        case .getSuper, .setSuper:
            try accessSuper(frame, pc)
            length = 5
        case .deleteMember:
            try deleteMember(frame, pc)
            length = 4
        case .toPropertyKey:
            try convertPropertyKey(frame, pc)
            length = 4

        // MARK: Literals
        case .newArray:
            try newArray(frame, pc)
            length = 4
        case .appendElements:
            try appendElements(frame, pc)
            length = 4
        case .appendSpread:
            try appendSpread(frame, pc)
            length = 3
        case .appendHoles:
            try appendHoles(frame, pc)
            length = 3
        case .newObject:
            try newObject(frame, pc)
            length = 3
        case .newObjectFromPlan:
            try newObjectFromPlan(frame, pc)
            length = 5
        case .defineProperty:
            try defineProperty(frame, pc)
            length = 4
        case .defineComputedProperty:
            try defineProperty(frame, pc)
            length = 5
        case .newFunction:
            newPooledFunction(frame, pc)
            length = 3
        case .newRegExp:
            try newRegExp(frame, pc)
            length = 3
        case .appendSubstitution:
            try appendSubstitution(frame, pc)
            length = 4
        case .templateObject:
            try templateObject(frame, pc)
            length = 3
        case .dynamicImport:
            try dynamicImport(frame, pc)
            length = 4

        // MARK: Calls
        case .call:
            let next = try call(frame, pc)
            return (next, next.pointee.instruction.unsafelyUnwrapped)
        case .callMethod:
            let next = try callMethod(frame, pc)
            return (next, next.pointee.instruction.unsafelyUnwrapped)
        case .callNamed:
            let next = try callNamed(frame, pc)
            return (next, next.pointee.instruction.unsafelyUnwrapped)
        case .callWithSpread:
            let next = try callWithSpread(frame, pc)
            return (next, next.pointee.instruction.unsafelyUnwrapped)
        case .applyElements, .applyElementsTo:
            let next = try applyElements(frame, pc)
            return (next, next.pointee.instruction.unsafelyUnwrapped)
        case .construct, .constructWithSpread, .superCall, .superCallWithSpread:
            let next = try construct(frame, pc)
            return (next, next.pointee.instruction.unsafelyUnwrapped)
        case .matchPattern: length = try matchPattern(frame, pc) ? Int(pc[5]) : 6

        // MARK: Iteration and patterns
        case .getIterator:
            try getIterator(frame, pc)
            length = 3
        case .iteratorNext, .iteratorValue:
            let next = try iteratorNext(frame, pc)
            return (next, next.pointee.instruction.unsafelyUnwrapped)
        case .iteratorRest:
            try iteratorRest(frame, pc)
            length = 3
        case .iteratorClose:
            try iteratorClose(frame, pc)
            length = 2
        case .forInStart:
            try forInStart(frame, pc)
            length = 3
        case .forInNext: length = try forInNext(frame, pc) ? 4 : Int(pc[3])
        case .getAsyncIterator:
            try getAsyncIterator(frame, pc)
            length = 3
        case .asyncNext:
            try asyncNext(frame, pc)
            length = 3
        case .iteratorResult: length = try iteratorResult(frame, pc) ? 4 : Int(pc[3])
        case .asyncClose: length = try asyncClose(frame, pc) ? 4 : Int(pc[3])
        case .checkClosed:
            try checkClosed(frame, pc)
            length = 3
        case .requireObject:
            try requireObject(frame, pc)
            length = 3
        case .restObject:
            try restObject(frame, pc)
            length = 5

        // MARK: Coroutines
        case .createGenerator:
            guard let caller = try createGenerator(frame, pc) else { return (nil, pc) }
            return (caller, caller.pointee.instruction.unsafelyUnwrapped)
        case .yield:
            guard let target = yieldValue(frame, pc) else { return (nil, pc) }
            return (target, target.pointee.instruction.unsafelyUnwrapped)
        case .yieldStar:
            guard let target = try yieldStar(frame, pc) else { return (nil, pc) }
            return (target, target.pointee.instruction.unsafelyUnwrapped)
        case .await:
            guard let caller = try awaitValue(frame, pc) else { return (nil, pc) }
            return (caller, caller.pointee.instruction.unsafelyUnwrapped)
        case .returnAsync:
            guard let caller = try returnFromAsync(frame, pc) else { return (nil, pc) }
            return (caller, caller.pointee.instruction.unsafelyUnwrapped)
        case .returnGenerator:
            guard let target = returnFromGenerator(frame, pc) else { return (nil, pc) }
            return (target, target.pointee.instruction.unsafelyUnwrapped)
        case .yieldAsync:
            guard let target = try yieldAsync(frame, pc) else { return (nil, pc) }
            return (target, target.pointee.instruction.unsafelyUnwrapped)
        case .delegate: length = try delegate(frame, pc) ? 5 : Int(pc[4])
        case .returnAsyncGenerator:
            try returnFromAsyncGenerator(frame, pc)
            return (nil, pc)

        // MARK: Completion
        case .return:
            guard let caller = try leave(frame, pc) else { return (nil, pc) }
            return (caller, caller.pointee.instruction.unsafelyUnwrapped)
        case .throw:
            guard let handling = raise(frame, pc) else { return (nil, pc) }
            return (handling, handling.pointee.instruction.unsafelyUnwrapped)
        case .endFinally:
            try endFinally(frame, pc)
            length = 2
        case .getDisposer:
            try getDisposer(frame, pc)
            length = 2
        case .dispose:
            try dispose(frame, pc)
            length = 4
        case .getAsyncDisposer:
            try getAsyncDisposer(frame, pc)
            length = 4
        case .disposeNext: length = try disposeNext(frame, pc) ? 6 : Int(pc[5])
        case .disposalFailed:
            disposalFailed(frame, pc)
            length = 3
        }
        return (frame, pc + length)
    }
}
