/// How `JSBytecode` runs: one function for each instruction, which ends by calling the function of the
/// next one.
///
/// Such a call is the last thing its function does and passes on what it got, so an optimized build turns
/// it into a jump and no instruction takes room on the native stack. Each function then has a jump of
/// its own to the next instruction, which the processor predicts from what followed that instruction
/// before. A single place that jumps to every instruction, as a `switch` in a loop is, cost three to
/// four cycles more for each instruction as soon as different ones follow each other.
///
/// The functions here are the common case of each instruction and work on numbers and other plain
/// values. They call nothing but the next function, so they need no frame on the native stack and save
/// no register. Everything else is in `JSInterpreter.perform`, which a function reaches through
/// `runSlowly`, and in a few functions for a part of an instruction that needs a call. No function
/// throws, because a function that can throw is never left with a jump. The general functions catch
/// the error of an instruction and go on at the handler that a function has for it. Without one, the
/// error is stored in the state and ends the chain.
///
/// A build without optimization turns no call into a jump. There each function stores where to go on
/// and returns, and `execute` calls the next one in a loop.
typealias JSHandler =
    @convention(c) (
        UnsafeMutableRawPointer, UnsafePointer<Int32>, UnsafeMutableRawPointer, UnsafeMutableRawPointer,
        UnsafeRawPointer, UnsafeMutableRawPointer, UnsafeMutableRawPointer, UnsafeRawPointer
    ) -> Void

// What every instruction gets, in this order: the state of the interpreter, the instruction, the
// registers and the frame of the function that runs, the constants, read caches and variables of its
// code, and the table of these functions.
// The names are short because every one of the functions lists all of them. The state and the frame
// have no type here, because the table holds functions with the calling convention of C. `state` and
// `frame` give them one.
private typealias S = UnsafeMutableRawPointer
private typealias PC = UnsafePointer<Int32>
private typealias R = UnsafeMutableRawPointer
private typealias F = UnsafeMutableRawPointer
private typealias K = UnsafeRawPointer
private typealias C = UnsafeMutableRawPointer
private typealias V = UnsafeMutableRawPointer
private typealias T = UnsafeRawPointer

/// Where the instructions of a build without optimization go on.
struct JSResumePoint {
    var pc: UnsafePointer<Int32>?
    var registers: UnsafeMutableRawPointer?
    var frame: JSFramePointer?
    var constants: UnsafeRawPointer?
    var readCaches: UnsafeMutableRawPointer?
    var variables: UnsafeMutableRawPointer?
}

extension JSInterpreter {
    /// Runs the `JSBytecode` of a frame, and of the frames that it calls, until the function returns.
    /// The value is in the register that the frame names then. An error that none of these functions
    /// handles has ended all of them when it is thrown.
    @inline(never)
    func execute(_ entry: JSFramePointer) throws {
        let state = executionState
        state.pointee.interpreter = Unmanaged.passUnretained(self)
        state.pointee.globalObject = Unmanaged.passUnretained(globalObject)
        state.pointee.handlers = jsHandlers
        let (registers, constants, readCaches, variables, pc) = parts(of: entry)
        var startFrame = entry
        var startPC = pc
        var startRegisters = registers
        var startConstants = constants
        var startReadCaches = readCaches
        var startVariables = variables
        #if arch(arm64) && os(macOS)
            let threshold = state.pointee.jitThreshold
            if threshold != .max {
                let tier2Threshold = state.pointee.tier2Threshold
                let isCompiled: Bool = entry.pointee.code._withUnsafeGuaranteedRef { code in
                    if tier2Threshold != .max {
                        if code.jitTier2Entry != nil { return true }
                        if code.jitEntry != nil {
                            if !code.jitIsSmallLeaf,
                                code.tier2DeoptCount < JSInterpreter.tier2MaxDeoptCount,
                                code.tier2Feedback?.tier2Disabled != true
                            {
                                let effectiveTier2 = JSInterpreter.tier2Threshold(
                                    base: tier2Threshold,
                                    wordCount: code.wordCount
                                )
                                let nextCount =
                                    code.callCount < effectiveTier2 ? code.callCount &+ 1 : code.callCount
                                code.callCount = nextCount
                                if nextCount >= effectiveTier2
                                    || (code.jitFastTicks >= max(UInt32(1), effectiveTier2 >> 6))
                                {
                                    return true
                                }
                            }
                            return !code.jitIsSmallLeaf || threshold == 1
                        }
                    } else if code.jitEntry != nil {
                        return !code.jitIsSmallLeaf || threshold == 1
                    }
                    if !code.jitAttempted {
                        let effectiveThreshold = JSInterpreter.baselineThreshold(
                            base: threshold,
                            wordCount: code.wordCount
                        )
                        let count = code.callCount &+ 1
                        code.callCount = count
                        if count >= effectiveThreshold {
                            if compileForJIT(code) != nil {
                                return !code.jitIsSmallLeaf || threshold == 1
                            }
                        }
                    } else if tier2Threshold != .max,
                        code.tier2DeoptCount < JSInterpreter.tier2MaxDeoptCount
                    {
                        if let fb = code.tier2Feedback {
                            if fb.tier2Disabled { return false }
                            if fb.profileSamples > 0 && fb.profileSamples <= fb.lastCompileAttemptSample {
                                return false
                            }
                        }
                        let effectiveTier2 = JSInterpreter.tier2Threshold(
                            base: tier2Threshold,
                            wordCount: code.wordCount
                        )
                        let tickThreshold = max(UInt32(1), effectiveTier2 >> 6)
                        if code.callCount == UInt32.max {
                            let info = Tier2Codegen.staticProfileInfo(code)
                            if !info.eligible {
                                code.tier2DeoptCount = JSInterpreter.tier2MaxDeoptCount
                                return false
                            }
                            let fb = code.ensureTier2Feedback()
                            fb.cachedMayBeEligible = true
                            fb.cachedLoopCount = info.loopCount
                            let postDeoptThreshold = max(UInt32(1), effectiveTier2 >> 1)
                            let next =
                                fb.deoptedCallCount < postDeoptThreshold
                                ? fb.deoptedCallCount &+ 1 : fb.deoptedCallCount
                            fb.deoptedCallCount = next
                            if next >= postDeoptThreshold || code.jitFastTicks >= tickThreshold {
                                return true
                            }
                        } else {
                            let count =
                                code.callCount < effectiveTier2 ? code.callCount &+ 1 : code.callCount
                            code.callCount = count
                            if count >= effectiveTier2 || code.jitFastTicks >= tickThreshold {
                                return true
                            }
                        }
                    }
                    return false
                }
                if isCompiled {
                    let (nextFrame, nextPC) = executeJITLoop(UnsafeMutableRawPointer(state), entry, pc)
                    guard let nextFrame, let nextPC else {
                        if let failure = state.pointee.failure {
                            state.pointee.failure = nil
                            throw failure
                        }
                        return
                    }
                    startFrame = nextFrame
                    startPC = nextPC
                    (startRegisters, startConstants, startReadCaches, startVariables, _) = parts(
                        of: startFrame
                    )
                }
            }
        #endif
        #if DEBUG
            var point = JSResumePoint(
                pc: startPC,
                registers: startRegisters,
                frame: startFrame,
                constants: startConstants,
                readCaches: startReadCaches,
                variables: startVariables
            )
            while let pc = point.pc {
                state.pointee.resume.pc = nil
                let handler = jsHandlers[Int(UInt8(truncatingIfNeeded: pc.pointee))]
                handler(
                    UnsafeMutableRawPointer(state),
                    pc,
                    point.registers.unsafelyUnwrapped,
                    UnsafeMutableRawPointer(point.frame.unsafelyUnwrapped),
                    point.constants.unsafelyUnwrapped,
                    point.readCaches.unsafelyUnwrapped,
                    point.variables.unsafelyUnwrapped,
                    UnsafeRawPointer(jsHandlers)
                )
                point = state.pointee.resume
            }
        #else
            next(
                UnsafeMutableRawPointer(state),
                startPC,
                startRegisters,
                UnsafeMutableRawPointer(startFrame),
                startConstants,
                startReadCaches,
                startVariables,
                UnsafeRawPointer(jsHandlers)
            )
        #endif
        if let failure = state.pointee.failure {
            state.pointee.failure = nil
            throw failure
        }
    }

    /// Carries out one instruction with the functions that handle every case of it. Returns the frame
    /// and the instruction to go on with, or no frame when the function that `execute` started has
    /// returned.
    @inline(__always)
    func perform(_ pc: UnsafePointer<Int32>, _ frame: JSFramePointer) throws -> (
        JSFramePointer?, UnsafePointer<Int32>
    ) {
        // `JSBytecode.defect` accepts no other byte, and the operands of each case are the ones that
        // `JSOpcode.format` lists.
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
        // Each of these functions returns the frame to go on in, with its next instruction.
        case .call: return started(try call(frame, pc))
        case .callMethod: return started(try callMethod(frame, pc))
        case .callNamed: return started(try callNamed(frame, pc))
        case .callWithSpread: return started(try callWithSpread(frame, pc))
        case .applyElements, .applyElementsTo: return started(try applyElements(frame, pc))
        case .construct, .constructWithSpread, .superCall, .superCallWithSpread:
            return started(try construct(frame, pc))
        case .matchPattern: length = try matchPattern(frame, pc) ? Int(pc[5]) : 6

        // MARK: Iteration and patterns
        case .getIterator:
            try getIterator(frame, pc)
            length = 3
        case .iteratorNext, .iteratorValue: return started(try iteratorNext(frame, pc))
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
        // Each of these functions returns no frame if other code goes on.
        case .createGenerator:
            guard let caller = try createGenerator(frame, pc) else { return (nil, pc) }
            return started(caller)
        case .yield:
            guard let target = yieldValue(frame, pc) else { return (nil, pc) }
            return started(target)
        case .yieldStar:
            guard let target = try yieldStar(frame, pc) else { return (nil, pc) }
            return started(target)
        case .await:
            guard let caller = try awaitValue(frame, pc) else { return (nil, pc) }
            return started(caller)
        case .returnAsync:
            guard let caller = try returnFromAsync(frame, pc) else { return (nil, pc) }
            return started(caller)
        case .returnGenerator:
            guard let target = returnFromGenerator(frame, pc) else { return (nil, pc) }
            return started(target)

        case .yieldAsync:
            guard let target = try yieldAsync(frame, pc) else { return (nil, pc) }
            return started(target)
        case .delegate: length = try delegate(frame, pc) ? 5 : Int(pc[4])
        case .returnAsyncGenerator:
            try returnFromAsyncGenerator(frame, pc)
            return (nil, pc)

        // MARK: Completion
        case .return:
            guard let caller = try leave(frame, pc) else { return (nil, pc) }
            return started(caller)
        case .throw:
            guard let handling = raise(frame, pc) else { return (nil, pc) }
            return started(handling)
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

    @inline(__always)
    private func started(_ frame: JSFramePointer) -> (JSFramePointer?, UnsafePointer<Int32>) {
        (frame, frame.pointee.instruction.unsafelyUnwrapped)
    }
}

/// What the instructions use of a frame: the registers, the tables of its code and the next instruction.
@inline(__always)
private func parts(of frame: JSFramePointer) -> (R, K, C, V, PC) {
    // The function in the first register of the window keeps the code.
    frame.pointee.code._withUnsafeGuaranteedRef { code in
        let code = unsafeDowncast(code, to: JSBytecode.self)
        return (
            UnsafeMutableRawPointer(frame.pointee.registers), UnsafeRawPointer(code.constants),
            UnsafeMutableRawPointer(code.readCaches.start), UnsafeMutableRawPointer(code.variables.start),
            frame.pointee.instruction.unsafelyUnwrapped
        )
    }
}

/// The write caches of the code that a frame runs. Few instructions use them, so they are not passed on.
@inline(__always)
private func writeCaches(of frame: JSFramePointer) -> UnsafeMutableRawPointer {
    frame.pointee.code._withUnsafeGuaranteedRef {
        UnsafeMutableRawPointer(unsafeDowncast($0, to: JSBytecode.self).writeCaches.start)
    }
}

// MARK: From one instruction to the next

/// Goes on with the instruction at `pc`.
@_transparent
private func next(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    #if DEBUG
        state(s).pointee.resume = JSResumePoint(
            pc: pc,
            registers: r,
            frame: frame(f),
            constants: k,
            readCaches: c,
            variables: v
        )
    #else
        let handler = t.assumingMemoryBound(to: JSHandler.self)[Int(UInt8(truncatingIfNeeded: pc.pointee))]
        handler(s, pc, r, f, k, c, v, t)
    #endif
}

/// Goes on at `pc` in a frame, with everything else read from the frame and the state again. A function
/// that makes a call uses this, so that it keeps little across the call.
@inline(__always)
private func resume(_ s: S, _ pc: PC, _ frame: JSFramePointer) {
    let (registers, constants, readCaches, variables, _) = parts(of: frame)
    next(
        s,
        pc,
        registers,
        UnsafeMutableRawPointer(frame),
        constants,
        readCaches,
        variables,
        UnsafeRawPointer(state(s).pointee.handlers.unsafelyUnwrapped)
    )
}

/// Dispatches compiled ARM64 frames in a flat loop, keeping native stack depth O(1) across
/// JS calls, returns, OSR entries, and exception handlers.
///
/// Must not match `run[A-Z][A-Za-z]*(_:_:_:_:_:_:_:_:)` because `agent/js-tail-calls` forbids
/// indirect calls (`blr`) inside `run*` handlers.
@inline(never)
private func executeJITLoop(
    _ s: S,
    _ initialFrame: JSFramePointer,
    _ initialPC: PC
) -> (JSFramePointer?, PC?) {
    #if arch(arm64) && os(macOS)
        var currentFrame = initialFrame
        var currentPC = initialPC
        var outFrame: UnsafeMutableRawPointer? = nil
        var outPC: UnsafePointer<Int32>? = nil
        let statePtr = state(s)
        let runtimePtr = JSJITRuntime.sharedPointer

        while true {
            let tier2Threshold = statePtr.pointee.tier2Threshold
            if tier2Threshold != .max {
                enum Tier2Action {
                    case none
                    case runTier2(UnsafeRawPointer)
                    case profileAndMaybeCompile(compileAfter: Bool)
                    case compileAndRun
                }
                let action: Tier2Action = currentFrame.pointee.code._withUnsafeGuaranteedRef { code in
                    let atEntry = currentPC == UnsafePointer(code.words)
                    if let t2 = code.jitTier2Entry {
                        if atEntry {
                            return .runTier2(t2)
                        }
                        let word = currentPC - UnsafePointer(code.words)
                        if let osr = code.jitTier2DeoptTable?.osrEntry(forWord: word, baseEntry: t2) {
                            return .runTier2(osr)
                        }
                    }
                    guard code.jitTier2Entry == nil,
                        code.tier2DeoptCount < JSInterpreter.tier2MaxDeoptCount,
                        code.tier2Feedback?.tier2Disabled != true
                    else {
                        return .none
                    }
                    let effectiveTier2 = JSInterpreter.tier2Threshold(
                        base: tier2Threshold,
                        wordCount: code.wordCount
                    )
                    let tickThreshold = max(UInt32(1), effectiveTier2 >> 6)
                    let samples = code.tier2Feedback?.profileSamples ?? 0
                    if atEntry {
                        let hot: Bool
                        if code.callCount == UInt32.max {
                            let postDeoptThreshold = max(UInt32(1), effectiveTier2 >> 1)
                            hot =
                                (code.tier2Feedback?.deoptedCallCount ?? 0) >= postDeoptThreshold
                                || code.jitFastTicks >= tickThreshold
                        } else {
                            let nextCount =
                                code.callCount < effectiveTier2 ? code.callCount &+ 1 : code.callCount
                            code.callCount = nextCount
                            hot = nextCount >= effectiveTier2 || code.jitFastTicks >= tickThreshold
                        }
                        if hot {
                            let info = Tier2Codegen.staticProfileInfo(code)
                            if !info.eligible {
                                code.tier2DeoptCount = JSInterpreter.tier2MaxDeoptCount
                                return .none
                            }
                            let lc = info.loopCount
                            let maxSamples = UInt16(min(lc + 1, 8))
                            if samples == 0
                                || (samples < maxSamples && lc > 1
                                    && code.tier2Feedback?.profiledEntry != true)
                            {
                                return .profileAndMaybeCompile(compileAfter: true)
                            }
                            if let fb = code.tier2Feedback, samples <= fb.lastCompileAttemptSample {
                                return .none
                            }
                            return .compileAndRun
                        }
                    } else if code.jitFastTicks >= tickThreshold {
                        let word = currentPC - UnsafePointer(code.words)
                        if samples > 0,
                            code.tier2Feedback?.profiledBackedgeWords.contains(word) == true
                        {
                            return .none
                        }
                        let info = Tier2Codegen.staticProfileInfo(code)
                        if !info.eligible {
                            code.tier2DeoptCount = JSInterpreter.tier2MaxDeoptCount
                            return .none
                        }
                        if samples == 0 {
                            return .profileAndMaybeCompile(compileAfter: true)
                        }
                        let loopCount = info.loopCount
                        let maxSamples = UInt16(min(loopCount + 1, 8))
                        if loopCount > 1 && samples < maxSamples {
                            return .profileAndMaybeCompile(compileAfter: true)
                        }
                        return .none
                    }
                    return .none
                }

                switch action {
                case .none:
                    break
                case .runTier2(let t2Entry):
                    let trampoline = unsafeBitCast(t2Entry, to: JSJITTrampoline.self)
                    let keepGoing = trampoline(
                        s,
                        UnsafeMutableRawPointer(currentFrame),
                        t2Entry,
                        &outFrame,
                        &outPC,
                        runtimePtr
                    )
                    guard keepGoing, let rawNextFrame = outFrame, let nextPC = outPC else {
                        return (nil, nil)
                    }
                    currentFrame = rawNextFrame.assumingMemoryBound(to: JSFrame.self)
                    currentPC = nextPC
                    clearCallerNativeResumes(from: currentFrame, stoppingAt: initialFrame.pointee.caller)
                    continue

                case .profileAndMaybeCompile(let compileAfter):
                    let profiledCode = currentFrame.pointee.code.takeUnretainedValue()
                    let info = Tier2Codegen.staticProfileInfo(profiledCode)
                    let loopCount = info.loopCount
                    let isSingleLoop = loopCount <= 1
                    let atBurstEntry = currentPC == UnsafePointer(profiledCode.words)
                    let burstWord = currentPC - UnsafePointer(profiledCode.words)
                    let fb = profiledCode.ensureTier2Feedback()
                    fb.cachedMayBeEligible = info.eligible
                    fb.cachedLoopCount = loopCount
                    if atBurstEntry {
                        fb.profiledEntry = true
                    } else {
                        fb.profiledBackedgeWords.insert(burstWord)
                    }
                    let burstSteps = loopCount >= 4 ? 2048 : (isSingleLoop ? 384 : 768)
                    let (nextFrame, nextPC, touchedCodes) = profileTier2Burst(
                        s,
                        currentFrame,
                        currentPC,
                        maxSteps: burstSteps,
                        stopAtBackedge: isSingleLoop || (!atBurstEntry && loopCount <= 3)
                    )
                    fb.profileSamples &+= 1
                    let shouldCompileNow =
                        compileAfter
                        && (isSingleLoop || loopCount <= 3 || atBurstEntry || fb.profileSamples >= 2)
                    if shouldCompileNow {
                        let maxSamples = UInt16(min(loopCount + 1, 8))
                        let allLoopsSampled =
                            !isSingleLoop && fb.profiledBackedgeWords.count >= loopCount
                        let disableOnReject =
                            isSingleLoop || allLoopsSampled || fb.profileSamples >= maxSamples
                            || (atBurstEntry && loopCount <= 1)
                        let interpreter = statePtr.pointee.interpreter.unsafelyUnwrapped
                        _ = interpreter._withUnsafeGuaranteedRef {
                            $0.compileForTier2JIT(profiledCode, disableOnReject: disableOnReject)
                        }
                    }
                    for touched in touchedCodes {
                        touched.tier2Feedback?.clearTransientCallees()
                    }
                    guard let nextFrame, let nextPC else {
                        return (nil, nil)
                    }
                    currentFrame = nextFrame
                    currentPC = nextPC
                    clearCallerNativeResumes(from: currentFrame, stoppingAt: initialFrame.pointee.caller)
                    continue

                case .compileAndRun:
                    let interpreter = statePtr.pointee.interpreter.unsafelyUnwrapped
                    let targetEntry: UnsafeRawPointer? = currentFrame.pointee.code._withUnsafeGuaranteedRef {
                        code in
                        guard
                            let t2Entry = interpreter._withUnsafeGuaranteedRef({
                                $0.compileForTier2JIT(code)
                            })
                        else {
                            return nil
                        }
                        if currentPC == UnsafePointer(code.words) {
                            return t2Entry
                        }
                        let word = currentPC - UnsafePointer(code.words)
                        return code.jitTier2DeoptTable?.osrEntry(forWord: word, baseEntry: t2Entry)
                    }
                    if let targetEntry {
                        let trampoline = unsafeBitCast(targetEntry, to: JSJITTrampoline.self)
                        let keepGoing = trampoline(
                            s,
                            UnsafeMutableRawPointer(currentFrame),
                            targetEntry,
                            &outFrame,
                            &outPC,
                            runtimePtr
                        )
                        guard keepGoing, let rawNextFrame = outFrame, let nextPC = outPC else {
                            return (nil, nil)
                        }
                        currentFrame = rawNextFrame.assumingMemoryBound(to: JSFrame.self)
                        currentPC = nextPC
                        clearCallerNativeResumes(from: currentFrame, stoppingAt: initialFrame.pointee.caller)
                        continue
                    }
                }
            }

            let (entry, offsets, words, wordCount, shouldTryCompile):
                (
                    UnsafeRawPointer?, UnsafeMutablePointer<UInt32>?, UnsafeMutablePointer<Int32>, Int, Bool
                ) = currentFrame.pointee.code._withUnsafeGuaranteedRef { code in
                    if let jitEntry = code.jitEntry
                        ?? (code.jitTier2Entry != nil ? code.tier2Feedback?.savedTier1Entry : nil),
                        let jitOffsets = code.jitOffsets
                    {
                        return (jitEntry, jitOffsets, code.words, code.wordCount, false)
                    }
                    if !code.jitAttempted {
                        let threshold = statePtr.pointee.jitThreshold
                        if threshold != .max {
                            let effectiveThreshold = JSInterpreter.baselineThreshold(
                                base: threshold,
                                wordCount: code.wordCount
                            )
                            if code.callCount >= effectiveThreshold {
                                return (nil, nil, code.words, code.wordCount, true)
                            }
                            if currentPC == UnsafePointer(code.words) {
                                let count = code.callCount &+ 1
                                code.callCount = count
                                if count >= effectiveThreshold {
                                    return (nil, nil, code.words, code.wordCount, true)
                                }
                            }
                        }
                    }
                    return (nil, nil, code.words, code.wordCount, false)
                }

            var resolvedEntry = entry
            var resolvedOffsets = offsets
            if shouldTryCompile {
                let interpreter = statePtr.pointee.interpreter.unsafelyUnwrapped
                resolvedEntry = currentFrame.pointee.code._withUnsafeGuaranteedRef { code in
                    interpreter._withUnsafeGuaranteedRef { $0.compileForJIT(code) }
                }
                if resolvedEntry != nil {
                    resolvedOffsets = currentFrame.pointee.code._withUnsafeGuaranteedRef { $0.jitOffsets }
                }
            }

            guard let jitEntry = resolvedEntry, let jitOffsets = resolvedOffsets else {
                return (currentFrame, currentPC)
            }

            let wordIndex = currentPC - UnsafePointer(words)
            guard wordIndex >= 0, wordIndex < wordCount else {
                return (currentFrame, currentPC)
            }
            let nativeOffset = jitOffsets[wordIndex]
            guard nativeOffset != UInt32.max else {
                return (currentFrame, currentPC)
            }

            let targetAddr = jitEntry + Int(nativeOffset)
            let trampoline = unsafeBitCast(jitEntry, to: JSJITTrampoline.self)
            let keepGoing = trampoline(
                s,
                UnsafeMutableRawPointer(currentFrame),
                targetAddr,
                &outFrame,
                &outPC,
                runtimePtr
            )
            guard keepGoing, let rawNextFrame = outFrame, let nextPC = outPC else {
                return (nil, nil)
            }
            currentFrame = rawNextFrame.assumingMemoryBound(to: JSFrame.self)
            currentPC = nextPC
            clearCallerNativeResumes(from: currentFrame, stoppingAt: initialFrame.pointee.caller)
        }
    #else
        return (initialFrame, initialPC)
    #endif
}

@inline(__always)
private func clearCallerNativeResumes(
    from currentFrame: JSFramePointer,
    stoppingAt stopCaller: JSFramePointer?
) {
    // The trampoline just restored C's `d8..d15`, so any promoted-loop `callerNativeResume`
    // on active ancestor frames must fall back to unpromoted `jitOffsets` on return.
    // Clear `currentFrame` unconditionally (it may have been pushed by a slow path with nil),
    // then walk ancestors stopping at the first already-nil entry (amortized O(1) per frame).
    currentFrame.pointee.callerNativeResume = nil
    var walk = currentFrame.pointee.caller
    while let f = walk {
        if f.pointee.callerNativeResume == nil { break }
        f.pointee.callerNativeResume = nil
        if f == stopCaller { break }
        walk = f.pointee.caller
    }
}

/// Runs a brief interpreter profiling burst (up to `maxSteps` bytecode instructions, or until
/// `startFrame` returns to its caller) to populate `JSTier2Feedback` for the active function and
/// its callees before Tier-2 compilation.
@inline(never)
private func profileTier2Burst(
    _ s: S,
    _ startFrame: JSFramePointer,
    _ startPC: PC,
    maxSteps: Int,
    stopAtBackedge: Bool
) -> (JSFramePointer?, PC?, [JSBytecode]) {
    let statePtr = state(s)
    let interpreter = statePtr.pointee.interpreter.unsafelyUnwrapped
    let stopCaller = startFrame.pointee.caller
    var frame = startFrame
    var pc = startPC
    var backedges = 0
    var rootSteps = 0
    let maxTotalSteps = maxSteps * 2
    var touchedCodes: [JSBytecode] = []
    var touchedIDs = Set<ObjectIdentifier>()
    for _ in 0..<maxTotalSteps {
        let curCode = frame.pointee.code.takeUnretainedValue()
        if touchedIDs.insert(ObjectIdentifier(curCode)).inserted {
            touchedCodes.append(curCode)
        }
        let inStartFrame = frame == startFrame
        if inStartFrame {
            rootSteps &+= 1
        }
        let isLoopBackedge =
            inStartFrame && UInt8(truncatingIfNeeded: pc.pointee) == JSOpcode.loop.rawValue
        jsJITRecordInstructionFeedback(frame: frame, pc: pc, isProfileBurst: true)
        do {
            let (nextFrame, nextPC) = try interpreter._withUnsafeGuaranteedRef {
                try $0.perform(pc, frame)
            }
            guard let nextFrame else {
                return (nil, nil, touchedCodes)
            }
            frame = nextFrame
            pc = nextPC
            if let stopCaller, frame == stopCaller {
                return (frame, pc, touchedCodes)
            }
            if stopAtBackedge && isLoopBackedge {
                backedges &+= 1
                // Stop right at a loop header once we have sampled enough iterations so Tier-2
                // can OSR-enter immediately on the very next loop dispatch!
                if backedges >= 8 && rootSteps >= 48 {
                    return (frame, pc, touchedCodes)
                }
            }
            if rootSteps >= maxSteps && frame == startFrame {
                return (frame, pc, touchedCodes)
            }
        } catch {
            let target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame, pc) }
            guard let target, let targetPC = target.pointee.instruction else {
                return (nil, nil, touchedCodes)
            }
            frame = target
            pc = targetPC
            if let stopCaller, frame == stopCaller {
                return (frame, pc, touchedCodes)
            }
        }
    }
    return (frame, pc, touchedCodes)
}

/// Bridges from the interpreter's tail-call dispatch chain into `executeJITLoop` and resumes
/// in the interpreter if JIT execution hands off to an uncompiled frame.
@inline(never)
private func runJITBridge(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let (nextFrame, nextPC) = executeJITLoop(s, frame(f), pc)
    guard let nextFrame, let nextPC else { return }
    resume(s, nextPC, nextFrame)
}

/// Carries out the instruction at `pc` in the general way and goes on behind it.
@inline(never)
private func runSlowly(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let interpreter = state(s).pointee.interpreter.unsafelyUnwrapped
    var target: JSFramePointer?
    var next = pc
    do {
        (target, next) = try interpreter._withUnsafeGuaranteedRef { try $0.perform(pc, frame(f)) }
    } catch {
        target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame(f), pc) }
        if let target { next = target.pointee.instruction.unsafelyUnwrapped }
    }
    // Without a frame, the function that `execute` started has returned or failed.
    guard let target else { return }
    #if arch(arm64) && os(macOS)
        let jitThreshold = state(s).pointee.jitThreshold
        if jitThreshold != .max {
            if target != frame(f),
                state(s).pointee.tier2Threshold != .max,
                target.pointee.code._withUnsafeGuaranteedRef({
                    $0.jitTier2Entry != nil && next == UnsafePointer($0.words)
                })
            {
                return runJITBridge(s, next, r, UnsafeMutableRawPointer(target), k, c, v, t)
            }
            if target == frame(f),
                UInt8(truncatingIfNeeded: pc.pointee) == JSOpcode.loop.rawValue,
                shouldLoopEnterJIT(
                    target.pointee.code,
                    targetPC: next,
                    jitThreshold: jitThreshold,
                    tier2Threshold: state(s).pointee.tier2Threshold
                )
            {
                return runJITBridge(s, next, r, UnsafeMutableRawPointer(target), k, c, v, t)
            }
        }
    #endif
    resume(s, next, target)
}

#if arch(arm64) && os(macOS)
    @inline(never)
    private func shouldLoopEnterJIT(
        _ codeRef: Unmanaged<JSBytecode>,
        targetPC: PC,
        jitThreshold: UInt32,
        tier2Threshold: UInt32
    ) -> Bool {
        codeRef._withUnsafeGuaranteedRef { code in
            if code.jitEntry != nil || code.jitTier2Entry != nil { return true }
            if !code.jitAttempted {
                // Each periodic `.loop` poll represents ~64 step charges; bump by 128 so hot
                // loops OSR-compile after ~2 polls (~128 steps) for small/medium functions while
                // large functions scale up proportionally via `baselineThreshold`.
                let effectiveThreshold = JSInterpreter.baselineThreshold(
                    base: jitThreshold,
                    wordCount: code.wordCount
                )
                let bumped = code.callCount > UInt32.max - 128 ? UInt32.max - 1 : code.callCount &+ 128
                code.callCount = bumped
                return bumped >= effectiveThreshold
            }
            if tier2Threshold != .max,
                code.jitTier2Entry == nil,
                code.tier2DeoptCount < JSInterpreter.tier2MaxDeoptCount,
                code.tier2Feedback?.tier2Disabled != true
            {
                let effectiveTier2 = JSInterpreter.tier2Threshold(
                    base: tier2Threshold,
                    wordCount: code.wordCount
                )
                let ticks = code.jitFastTicks &+ 1
                code.jitFastTicks = ticks
                if ticks >= max(UInt32(1), effectiveTier2 >> 6) {
                    let info = Tier2Codegen.staticProfileInfo(code)
                    if !info.eligible {
                        code.tier2DeoptCount = JSInterpreter.tier2MaxDeoptCount
                        return false
                    }
                    let samples = code.tier2Feedback?.profileSamples ?? 0
                    if samples > 0 {
                        let word = targetPC - UnsafePointer(code.words)
                        if code.tier2Feedback?.profiledBackedgeWords.contains(word) == true {
                            return false
                        }
                        let loopCount = info.loopCount
                        let maxSamples = UInt16(min(loopCount + 1, 8))
                        guard loopCount > 1 && samples < maxSamples else { return false }
                    }
                    return true
                }
            }
            return false
        }
    }
#endif

/// The general case of the instructions that reach it most, for values that are strings or for objects
/// that are no arrays. It keeps less across the call than `runSlowly` does. It is one function for all
/// of them, because the compiler merges functions that differ only in what they call, and the merged
/// one is no longer reached with a jump.
@inline(never)
private func runFrequentSlowly(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let interpreter = state(s).pointee.interpreter.unsafelyUnwrapped
    var target: JSFramePointer? = frame(f)
    var next = pc
    do {
        next =
            pc
            + (try interpreter._withUnsafeGuaranteedRef { interpreter in
                switch unsafeBitCast(UInt8(truncatingIfNeeded: pc.pointee), to: JSOpcode.self) {
                case .getNamed:
                    try interpreter.getNamed(frame(f), pc)
                    return 5
                case .getLength:
                    try interpreter.getLength(frame(f), pc)
                    return 5
                case .setNamed:
                    try interpreter.setNamed(frame(f), pc)
                    return 5
                case .getElement:
                    try interpreter.getElement(frame(f), pc)
                    return 4
                case .setElement:
                    try interpreter.setElement(frame(f), pc)
                    return 4
                case .getVariable:
                    try interpreter.getVariable(frame(f), pc)
                    return 3
                case .setVariable:
                    try interpreter.setVariable(frame(f), pc)
                    return 3
                default:
                    try interpreter.applyBinary(frame(f), pc)
                    return 4
                }
            })
    } catch {
        target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame(f), pc) }
        if let target { next = target.pointee.instruction.unsafelyUnwrapped }
    }
    guard let target else { return }
    resume(s, next, target)
}

/// Handles the common literal and scope-management instructions directly without entering `perform`'s
/// large dispatch switch or exception frame.
@inline(never)
private func runFastLiteralOrScope(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let interpreter = state(s).pointee.interpreter.unsafelyUnwrapped
    var target: JSFramePointer? = frame(f)
    var next = pc
    do {
        next =
            pc
            + (try interpreter._withUnsafeGuaranteedRef { interpreter in
                switch unsafeBitCast(UInt8(truncatingIfNeeded: pc.pointee), to: JSOpcode.self) {
                case .newObject:
                    interpreter.newObjectFast(frame(f), pc)
                    return 3
                case .newArray:
                    interpreter.newArrayFast(frame(f), pc)
                    return 4
                case .newObjectFromPlan:
                    interpreter.newObjectFromPlanFast(frame(f), pc)
                    return 5
                case .newFunction:
                    interpreter.newPooledFunction(frame(f), pc)
                    return 3
                case .appendSpread:
                    try interpreter.appendSpreadFast(frame(f), pc)
                    return 3
                case .pushScope:
                    try interpreter.pushScope(frame(f), pc)
                    return 2
                case .popScope:
                    try interpreter.popScope(frame(f))
                    return 1
                default:
                    try interpreter.copyScope(frame(f))
                    return 1
                }
            })
    } catch {
        target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame(f), pc) }
        if let target { next = target.pointee.instruction.unsafelyUnwrapped }
    }
    guard let target else { return }
    resume(s, next, target)
}

/// The same for the instructions that use a private name, which all have the same length.
@inline(never)
private func runPrivateSlowly(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let interpreter = state(s).pointee.interpreter.unsafelyUnwrapped
    var target: JSFramePointer? = frame(f)
    var next = pc + 4
    do {
        try interpreter._withUnsafeGuaranteedRef { interpreter in
            switch unsafeBitCast(UInt8(truncatingIfNeeded: pc.pointee), to: JSOpcode.self) {
            case .getPrivate: try interpreter.getPrivate(frame(f), pc)
            case .setPrivate: try interpreter.setPrivate(frame(f), pc)
            default: try interpreter.hasPrivate(frame(f), pc)
            }
        }
    } catch {
        target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame(f), pc) }
        if let target { next = target.pointee.instruction.unsafelyUnwrapped }
    }
    guard let target else { return }
    resume(s, next, target)
}

/// Carries out the call at `pc` with the direct body of its function, and charges the steps of a call.
/// Returns false, with nothing done, if the body does not take the call or a step has to do more.
///
/// The call through a pointer is here and not in the function of an instruction, where only the next
/// instruction is reached through one.
@inline(never)
func callDirectly(
    _ direct: JSDirectBody,
    _ state: UnsafeMutablePointer<JSInterpreter.ExecutionState>,
    _ pc: UnsafePointer<Int32>,
    _ r: UnsafeMutableRawPointer
) -> Bool {
    let window = pc.register(2, r)
    let result = pc.register(1, r)
    let remaining = state.pointee.stepsRemaining
    let opcode = UInt8(truncatingIfNeeded: pc.pointee)
    let isMethod = opcode == JSOpcode.callMethod.rawValue || opcode == JSOpcode.callNamed.rawValue
    // A call that is none of a method has no receiver.
    guard remaining & 63 >= 2, isMethod || (window + 1).isPlain else { return false }
    if !isMethod { (window + 1).setUndefined() }
    let arguments = UnsafeRawPointer(window - JSBytecode.functionRegister)
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped.toOpaque()
    // The body stores over plain data only.
    if result.words.pointee.isReferenceFree {
        guard direct(arguments, Int(pc[3]), result, interpreter) else { return false }
    } else {
        var value = JSValueWords(payload: 0, upper: 0, high: 0, tag: JSValueWords.undefinedTag)
        let ok = withUnsafeMutablePointer(to: &value) { pointer in
            direct(arguments, Int(pc[3]), pointer, interpreter)
        }
        guard ok else { return false }
        result.end()
        result.words.pointee = value
    }
    state.pointee.stepsRemaining = remaining &- 2
    return true
}

/// Calls a direct built-in getter without building an argument list.
@inline(never)
func callGetterDirectly(
    _ direct: JSDirectBody,
    _ getter: JSValueWords,
    _ receiver: JSValueWords,
    _ target: UnsafeMutablePointer<JSValue>,
    _ state: UnsafeMutablePointer<JSInterpreter.ExecutionState>
) -> Bool {
    let remaining = state.pointee.stepsRemaining
    guard remaining & 63 >= 2 else { return false }
    var window = (getter, receiver)
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped.toOpaque()
    let isDone = withUnsafePointer(to: &window) { pointer in
        let arguments = UnsafeRawPointer(pointer) + 2 * MemoryLayout<JSValue>.stride
        if target.isPlain {
            return direct(arguments, 0, target, interpreter)
        }
        var value = JSValueWords(payload: 0, upper: 0, high: 0, tag: JSValueWords.undefinedTag)
        let ok = withUnsafeMutablePointer(to: &value) { pointer in
            direct(arguments, 0, pointer, interpreter)
        }
        guard ok else { return false }
        target.end()
        target.words.pointee = value
        return true
    }
    guard isDone else { return false }
    state.pointee.stepsRemaining = remaining &- 2
    return true
}

/// The general case of a call whose callee is already in `window[0]`.
@inline(never)
private func runCallSlowly(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    // A built-in that takes its arguments where they are needs no frame, no list and no way to fail.
    let opcode = UInt8(truncatingIfNeeded: pc.pointee)
    let step = opcode == JSOpcode.callNamed.rawValue ? JSBytecode.callNamedLength : JSBytecode.callLength
    let window = pc.register(2, r)
    if window.isObject, let direct = window.knownObject._withUnsafeGuaranteedRef({ $0.directBody }),
        callDirectly(direct, state(s), pc, r)
    {
        return next(s, pc + step, r, f, k, c, v, t)
    }
    let interpreter = state(s).pointee.interpreter.unsafelyUnwrapped
    var target: JSFramePointer?
    do {
        target = try interpreter._withUnsafeGuaranteedRef { interpreter in
            if opcode == JSOpcode.callMethod.rawValue || opcode == JSOpcode.callNamed.rawValue {
                return try interpreter.callMethod(frame(f), pc)
            }
            return try interpreter.call(frame(f), pc)
        }
    } catch {
        target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame(f), pc) }
    }
    // The frame says where it goes on: in the function that the call has entered, behind a call that
    // is complete, or at a handler.
    guard let target else { return }
    let nextPC = target.pointee.instruction.unsafelyUnwrapped
    #if arch(arm64) && os(macOS)
        if state(s).pointee.tier2Threshold != .max,
            target != frame(f),
            target.pointee.code._withUnsafeGuaranteedRef({
                $0.jitTier2Entry != nil && nextPC == UnsafePointer($0.words)
            })
        {
            return runJITBridge(s, nextPC, r, UnsafeMutableRawPointer(target), k, c, v, t)
        }
    #endif
    resume(s, nextPC, target)
}

/// The general case of `callNamed`, when the property lookup missed the inline cache or the receiver is
/// not an object.
@inline(never)
private func runCallNamedSlowly(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let interpreter = state(s).pointee.interpreter.unsafelyUnwrapped
    var target: JSFramePointer?
    do {
        target = try interpreter._withUnsafeGuaranteedRef { try $0.callNamed(frame(f), pc) }
    } catch {
        target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame(f), pc) }
    }
    guard let target else { return }
    let nextPC = target.pointee.instruction.unsafelyUnwrapped
    #if arch(arm64) && os(macOS)
        if state(s).pointee.tier2Threshold != .max,
            target != frame(f),
            target.pointee.code._withUnsafeGuaranteedRef({
                $0.jitTier2Entry != nil && nextPC == UnsafePointer($0.words)
            })
        {
            return runJITBridge(s, nextPC, r, UnsafeMutableRawPointer(target), k, c, v, t)
        }
    #endif
    resume(s, nextPC, target)
}

/// Ends the value in the register that the instruction at `pc` writes, and carries the instruction out
/// again. The instructions that compute plain data from plain data come here when their register
/// holds a string or an object, which is then none of their operands.
@inline(never)
private func runClearingTarget(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    pc.register(1, r).end()
    resume(s, pc, frame(f))
}

/// Releases an object, recycling it into its realm's pool when uniquely referenced and poolable.
@inline(__always)
func releaseOrRecycle(_ object: Unmanaged<JSObject>) {
    if object._withUnsafeGuaranteedRef({ $0.isPoolable }),
        object.isOnlyReference,
        let realm = object._withUnsafeGuaranteedRef({ $0.realm }),
        realm.allowsObjectPooling
    {
        realm.recycleUnmanaged(object)
        return
    }
    object.release()
}

/// Copies a value that is not plain, or over one that is not, and goes on at `pc`.
@inline(never)
private func runCopy(
    _ s: S,
    _ pc: PC,
    _ f: F,
    _ target: UnsafeMutablePointer<JSValue>,
    _ source: UnsafePointer<JSValue>
) {
    if target.words.pointee.isSame(as: source.words.pointee) {
        // The value is in place with its references, as the function and the receiver of a call in a
        // loop are.
    } else if source.isPlain || source.isObject, target.isPlain || target.isObject {
        // Objects are the values that are copied most after numbers.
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
    resume(s, pc, frame(f))
}

/// Copies an object over plain data and goes on at `pc`. A function that reads an object of the code
/// around it does this for each read.
@inline(never)
private func runCopyObject(
    _ s: S,
    _ pc: PC,
    _ f: F,
    _ target: UnsafeMutablePointer<JSValue>,
    _ source: UnsafePointer<JSValue>
) {
    _ = source.knownObject.retain()
    target.copyPayloadAndTag(from: source)
    resume(s, pc, frame(f))
}

/// Copies plain data over an object and goes on at `pc`. The value that an instruction computes from an
/// object often takes the register of the object.
@inline(never)
private func runCopyOverObject(
    _ s: S,
    _ pc: PC,
    _ f: F,
    _ target: UnsafeMutablePointer<JSValue>,
    _ source: UnsafePointer<JSValue>
) {
    let old = target.knownObject
    if source.isNumberOrBoolean {
        target.copyPayloadAndTag(from: source)
    } else {
        target.words.pointee = source.words.pointee
    }
    releaseOrRecycle(old)
    resume(s, pc, frame(f))
}

/// Copies a value and goes on at `pc`.
@inline(__always)
private func copy(
    _ source: UnsafePointer<JSValue>,
    to target: UnsafeMutablePointer<JSValue>,
    _ s: S,
    _ pc: PC,
    _ r: R,
    _ f: F,
    _ k: K,
    _ c: C,
    _ v: V,
    _ t: T
) {
    if target.isPlain {
        if source.isNumberOrBoolean {
            target.copyPayloadAndTag(from: source)
            return next(s, pc, r, f, k, c, v, t)
        }
        if source.words.pointee.isReferenceFree {
            target.words.pointee = source.words.pointee
            return next(s, pc, r, f, k, c, v, t)
        }
        if source.isObject { return runCopyObject(s, pc, f, target, source) }
    } else if target.isObject {
        // The function of a call in a loop is in place with its reference from the last time.
        if source.isObject, target.words.pointee.payload.bitPattern == source.words.pointee.payload.bitPattern
        {
            return next(s, pc, r, f, k, c, v, t)
        }
        if source.isPlain { return runCopyOverObject(s, pc, f, target, source) }
    }
    return runCopy(s, pc, f, target, source)
}

// MARK: Moves

@inline(__always)
private func runLoadConstant(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    copy(pc.constant(2, k), to: pc.register(1, r), s, pc + 3, r, f, k, c, v, t)
}

@inline(__always)
private func runLoadUndefined(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let target = pc.register(1, r)
    guard target.isPlain else { return runClearingTarget(s, pc, r, f, k, c, v, t) }
    target.setUndefined()
    next(s, pc + 2, r, f, k, c, v, t)
}

@inline(__always)
private func runLoadNull(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let target = pc.register(1, r)
    guard target.isPlain else { return runClearingTarget(s, pc, r, f, k, c, v, t) }
    target.setNull()
    next(s, pc + 2, r, f, k, c, v, t)
}

@inline(__always)
private func runLoadTrue(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let target = pc.register(1, r)
    guard target.isPlain else { return runClearingTarget(s, pc, r, f, k, c, v, t) }
    target.setBoolean(true)
    next(s, pc + 2, r, f, k, c, v, t)
}

@inline(__always)
private func runLoadFalse(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let target = pc.register(1, r)
    guard target.isPlain else { return runClearingTarget(s, pc, r, f, k, c, v, t) }
    target.setBoolean(false)
    next(s, pc + 2, r, f, k, c, v, t)
}

@inline(__always)
private func runMove(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    copy(UnsafePointer(pc.register(2, r)), to: pc.register(1, r), s, pc + 3, r, f, k, c, v, t)
}

// MARK: Operators

/// An operator on two numbers in registers.
@inline(__always)
private func combine(
    _ operation: JSNumericOperation,
    _ s: S,
    _ pc: PC,
    _ r: R,
    _ f: F,
    _ k: K,
    _ c: C,
    _ v: V,
    _ t: T
) {
    let left = pc.register(2, r)
    let right = pc.register(3, r)
    let target = pc.register(1, r)
    guard left.isNumber, right.isNumber else { return runFrequentSlowly(s, pc, r, f, k, c, v, t) }
    guard target.isPlain else { return runClearingTarget(s, pc, r, f, k, c, v, t) }
    target.setNumber(operation.apply(left.number, right.number))
    next(s, pc + 4, r, f, k, c, v, t)
}

/// The same with a number constant on the right.
@inline(__always)
private func combineNumber(
    _ operation: JSNumericOperation,
    _ s: S,
    _ pc: PC,
    _ r: R,
    _ f: F,
    _ k: K,
    _ c: C,
    _ v: V,
    _ t: T
) {
    let left = pc.register(2, r)
    let target = pc.register(1, r)
    guard left.isNumber else { return runFrequentSlowly(s, pc, r, f, k, c, v, t) }
    guard target.isPlain else { return runClearingTarget(s, pc, r, f, k, c, v, t) }
    target.setNumber(operation.apply(left.number, pc.constant(3, k).number))
    next(s, pc + 4, r, f, k, c, v, t)
}

/// A remainder of positive integers. The exact remainder of other numbers needs a call.
@inline(__always)
private func remainder(
    _ right: UnsafePointer<JSValue>,
    _ s: S,
    _ pc: PC,
    _ r: R,
    _ f: F,
    _ k: K,
    _ c: C,
    _ v: V,
    _ t: T
) {
    let left = pc.register(2, r)
    let target = pc.register(1, r)
    guard left.isNumber, right.isNumber else { return runFrequentSlowly(s, pc, r, f, k, c, v, t) }
    guard target.isPlain else { return runClearingTarget(s, pc, r, f, k, c, v, t) }
    let dividend = JSNumber.toInt32(left.number)
    let divisor = JSNumber.toInt32(right.number)
    guard dividend > 0, divisor > 0, Double(dividend) == left.number, Double(divisor) == right.number else {
        return runFrequentSlowly(s, pc, r, f, k, c, v, t)
    }
    target.setNumber(Double(UInt32(bitPattern: dividend) % UInt32(bitPattern: divisor)))
    next(s, pc + 4, r, f, k, c, v, t)
}

@inline(__always)
private func runAdd(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    combine(.add, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runAddNumber(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    combineNumber(.add, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runSubtract(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    combine(.subtract, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runSubtractNumber(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    combineNumber(.subtract, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runMultiply(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    combine(.multiply, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runMultiplyNumber(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    combineNumber(.multiply, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runDivide(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    combine(.divide, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runDivideNumber(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    combineNumber(.divide, s, pc, r, f, k, c, v, t)
}

private func runBitwiseAnd(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    combine(.bitwiseAnd, s, pc, r, f, k, c, v, t)
}

private func runBitwiseAndNumber(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    combineNumber(.bitwiseAnd, s, pc, r, f, k, c, v, t)
}

private func runBitwiseOr(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    combine(.bitwiseOr, s, pc, r, f, k, c, v, t)
}

private func runBitwiseOrNumber(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    combineNumber(.bitwiseOr, s, pc, r, f, k, c, v, t)
}

private func runBitwiseXor(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    combine(.bitwiseXor, s, pc, r, f, k, c, v, t)
}

private func runBitwiseXorNumber(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    combineNumber(.bitwiseXor, s, pc, r, f, k, c, v, t)
}

private func runLeftShift(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    combine(.leftShift, s, pc, r, f, k, c, v, t)
}

private func runLeftShiftNumber(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    combineNumber(.leftShift, s, pc, r, f, k, c, v, t)
}

private func runRightShift(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    combine(.rightShift, s, pc, r, f, k, c, v, t)
}

private func runRightShiftNumber(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    combineNumber(.rightShift, s, pc, r, f, k, c, v, t)
}

private func runUnsignedRightShift(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    combine(.unsignedRightShift, s, pc, r, f, k, c, v, t)
}

private func runUnsignedRightShiftNumber(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    combineNumber(.unsignedRightShift, s, pc, r, f, k, c, v, t)
}

private func runRemainder(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    remainder(UnsafePointer(pc.register(3, r)), s, pc, r, f, k, c, v, t)
}

private func runRemainderNumber(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    remainder(pc.constant(3, k), s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runNegate(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let operand = pc.register(2, r)
    let target = pc.register(1, r)
    guard operand.isNumber else { return runSlowly(s, pc, r, f, k, c, v, t) }
    guard target.isPlain else { return runClearingTarget(s, pc, r, f, k, c, v, t) }
    target.setNumber(-operand.number)
    next(s, pc + 3, r, f, k, c, v, t)
}

private func runBitwiseNot(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let operand = pc.register(2, r)
    let target = pc.register(1, r)
    guard operand.isNumber else { return runSlowly(s, pc, r, f, k, c, v, t) }
    guard target.isPlain else { return runClearingTarget(s, pc, r, f, k, c, v, t) }
    target.setNumber(Double(~JSNumber.toInt32(operand.number)))
    next(s, pc + 3, r, f, k, c, v, t)
}

@inline(__always)
private func runToNumber(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let operand = pc.register(2, r)
    let target = pc.register(1, r)
    guard operand.isNumber else { return runSlowly(s, pc, r, f, k, c, v, t) }
    guard target.isPlain else { return runClearingTarget(s, pc, r, f, k, c, v, t) }
    target.setNumber(operand.number)
    next(s, pc + 3, r, f, k, c, v, t)
}

@inline(__always)
private func runNot(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let target = pc.register(1, r)
    guard let truth = pc.register(2, r).plainTruth else { return runSlowly(s, pc, r, f, k, c, v, t) }
    guard target.isPlain else { return runClearingTarget(s, pc, r, f, k, c, v, t) }
    target.setBoolean(!truth)
    next(s, pc + 3, r, f, k, c, v, t)
}

@inline(__always)
private func runIncrement(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let target = pc.register(1, r)
    guard target.isNumber else { return runSlowly(s, pc, r, f, k, c, v, t) }
    target.words.pointee.payload = target.number + 1
    next(s, pc + 2, r, f, k, c, v, t)
}

@inline(__always)
private func runPostIncrement(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let operand = pc.register(2, r)
    let target = pc.register(1, r)
    guard operand.isNumber else { return runSlowly(s, pc, r, f, k, c, v, t) }
    guard target.isPlain else { return runClearingTarget(s, pc, r, f, k, c, v, t) }
    let number = operand.number
    operand.words.pointee.payload = number + 1
    target.setNumber(number)
    next(s, pc + 3, r, f, k, c, v, t)
}

@inline(__always)
private func runDecrement(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let target = pc.register(1, r)
    guard target.isNumber else { return runSlowly(s, pc, r, f, k, c, v, t) }
    target.words.pointee.payload = target.number - 1
    next(s, pc + 2, r, f, k, c, v, t)
}

@inline(__always)
private func runPostDecrement(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let operand = pc.register(2, r)
    let target = pc.register(1, r)
    guard operand.isNumber else { return runSlowly(s, pc, r, f, k, c, v, t) }
    guard target.isPlain else { return runClearingTarget(s, pc, r, f, k, c, v, t) }
    let number = operand.number
    operand.words.pointee.payload = number - 1
    target.setNumber(number)
    next(s, pc + 3, r, f, k, c, v, t)
}

// MARK: Comparison

@inline(__always)
private func compare(
    _ comparison: JSNumericComparison,
    _ s: S,
    _ pc: PC,
    _ r: R,
    _ f: F,
    _ k: K,
    _ c: C,
    _ v: V,
    _ t: T
) {
    let left = pc.register(2, r)
    let right = pc.register(3, r)
    let target = pc.register(1, r)
    guard left.isNumber, right.isNumber else { return runSlowly(s, pc, r, f, k, c, v, t) }
    guard target.isPlain else { return runClearingTarget(s, pc, r, f, k, c, v, t) }
    target.setBoolean(comparison.compare(left.number, right.number))
    next(s, pc + 4, r, f, k, c, v, t)
}

@inline(__always)
private func equate(
    isNegated: Bool,
    _ s: S,
    _ pc: PC,
    _ r: R,
    _ f: F,
    _ k: K,
    _ c: C,
    _ v: V,
    _ t: T
) {
    let left = pc.register(2, r)
    let right = pc.register(3, r)
    let target = pc.register(1, r)
    guard left.isNumber, right.isNumber else { return runEquateSlowly(s, pc, r, f, k, c, v, t) }
    guard target.isPlain else { return runClearingTarget(s, pc, r, f, k, c, v, t) }
    target.setBoolean((left.number == right.number) != isNegated)
    next(s, pc + 4, r, f, k, c, v, t)
}

@inline(never)
private func runEquateSlowly(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let opcode = unsafeBitCast(UInt8(truncatingIfNeeded: pc.pointee), to: JSOpcode.self)
    let left = pc.register(2, r)
    let right = pc.register(3, r)
    let target = pc.register(1, r)
    let isEqual: Bool
    if left.words.pointee.isInlineString || right.words.pointee.isInlineString {
        isEqual = left.words.pointee.isSame(as: right.words.pointee)
    } else {
        isEqual = JSInterpreter.isStrictlyEqual(left.pointee, right.pointee)
    }
    let value = isEqual == (opcode == .strictlyEqual)
    guard target.isPlain else { return runStoreBoolean4(s, pc, f, target, value) }
    target.setBoolean(value)
    next(s, pc + 4, r, f, k, c, v, t)
}

@inline(__always)
private func runLess(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    compare(.less, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runGreater(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    compare(.greater, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runLessOrEqual(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    compare(.lessOrEqual, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runGreaterOrEqual(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    compare(.greaterOrEqual, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runStrictlyEqual(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    equate(isNegated: false, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runStrictlyNotEqual(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    equate(isNegated: true, s, pc, r, f, k, c, v, t)
}

// MARK: Branches

// A negated branch negates the result and never the operator, because no comparison holds for NaN.

@inline(__always)
private func branch(
    _ comparison: JSNumericComparison,
    isNegated: Bool,
    _ s: S,
    _ pc: PC,
    _ r: R,
    _ f: F,
    _ k: K,
    _ c: C,
    _ v: V,
    _ t: T
) {
    let left = pc.register(1, r)
    let right = pc.register(2, r)
    guard left.isNumber, right.isNumber else { return runSlowly(s, pc, r, f, k, c, v, t) }
    let jumps = comparison.compare(left.number, right.number) != isNegated
    next(s, pc + (jumps ? Int(pc[3]) : 4), r, f, k, c, v, t)
}

@inline(__always)
private func branchNumber(
    _ comparison: JSNumericComparison,
    isNegated: Bool,
    _ s: S,
    _ pc: PC,
    _ r: R,
    _ f: F,
    _ k: K,
    _ c: C,
    _ v: V,
    _ t: T
) {
    let left = pc.register(1, r)
    guard left.isNumber else { return runSlowly(s, pc, r, f, k, c, v, t) }
    let jumps = comparison.compare(left.number, pc.constant(2, k).number) != isNegated
    next(s, pc + (jumps ? Int(pc[3]) : 4), r, f, k, c, v, t)
}

@inline(__always)
private func branchEqual(
    _ right: UnsafePointer<JSValue>,
    isNegated: Bool,
    _ s: S,
    _ pc: PC,
    _ r: R,
    _ f: F,
    _ k: K,
    _ c: C,
    _ v: V,
    _ t: T
) {
    let left = pc.register(1, r)
    guard left.isNumber, right.isNumber else { return runEqualSlowly(s, pc, r, f, k, c, v, t) }
    let jumps = (left.number == right.number) != isNegated
    next(s, pc + (jumps ? Int(pc[3]) : 4), r, f, k, c, v, t)
}

/// The branches on strict equality for values that are not two numbers, which are strings in most
/// code. The comparison runs nothing of a script and cannot fail.
@inline(never)
private func runEqualSlowly(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let opcode = unsafeBitCast(UInt8(truncatingIfNeeded: pc.pointee), to: JSOpcode.self)
    let hasConstant = opcode == .jumpIfStrictlyEqualNumber || opcode == .jumpIfStrictlyNotEqualNumber
    let left = pc.register(1, r)
    let right = hasConstant ? pc.constant(2, k) : UnsafePointer(pc.register(2, r))
    let isEqual: Bool
    if left.words.pointee.isInlineString || right.words.pointee.isInlineString {
        isEqual = left.words.pointee.isSame(as: right.words.pointee)
    } else {
        isEqual = JSInterpreter.isStrictlyEqual(left.pointee, right.pointee)
    }
    let jumps = isEqual == (opcode == .jumpIfStrictlyEqual || opcode == .jumpIfStrictlyEqualNumber)
    next(s, pc + (jumps ? Int(pc[3]) : 4), r, f, k, c, v, t)
}

@inline(__always)
private func branchTruth(
    isNegated: Bool,
    _ s: S,
    _ pc: PC,
    _ r: R,
    _ f: F,
    _ k: K,
    _ c: C,
    _ v: V,
    _ t: T
) {
    guard let truth = pc.register(1, r).plainTruth else { return runSlowly(s, pc, r, f, k, c, v, t) }
    next(s, pc + (truth != isNegated ? Int(pc[2]) : 3), r, f, k, c, v, t)
}

@inline(__always)
private func runJump(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    next(s, pc + Int(pc[1]), r, f, k, c, v, t)
}

@inline(__always)
private func runJumpIfTrue(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    branchTruth(isNegated: false, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runJumpIfFalse(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    branchTruth(isNegated: true, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runJumpIfNullish(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    next(s, pc + (pc.register(1, r).isNullish ? Int(pc[2]) : 3), r, f, k, c, v, t)
}

@inline(__always)
private func runJumpIfNotNullish(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    next(s, pc + (pc.register(1, r).isNullish ? 3 : Int(pc[2])), r, f, k, c, v, t)
}

@inline(__always)
private func runJumpIfLess(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    branch(.less, isNegated: false, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runJumpIfNotLess(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    branch(.less, isNegated: true, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runJumpIfLessNumber(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    branchNumber(.less, isNegated: false, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runJumpIfNotLessNumber(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    branchNumber(.less, isNegated: true, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runJumpIfGreater(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    branch(.greater, isNegated: false, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runJumpIfNotGreater(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    branch(.greater, isNegated: true, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runJumpIfGreaterNumber(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    branchNumber(.greater, isNegated: false, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runJumpIfNotGreaterNumber(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    branchNumber(.greater, isNegated: true, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runJumpIfLessOrEqual(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    branch(.lessOrEqual, isNegated: false, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runJumpIfNotLessOrEqual(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    branch(.lessOrEqual, isNegated: true, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runJumpIfLessOrEqualNumber(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    branchNumber(.lessOrEqual, isNegated: false, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runJumpIfNotLessOrEqualNumber(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    branchNumber(.lessOrEqual, isNegated: true, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runJumpIfGreaterOrEqual(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    branch(.greaterOrEqual, isNegated: false, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runJumpIfNotGreaterOrEqual(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    branch(.greaterOrEqual, isNegated: true, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runJumpIfGreaterOrEqualNumber(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    branchNumber(.greaterOrEqual, isNegated: false, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runJumpIfNotGreaterOrEqualNumber(
    _ s: S,
    _ pc: PC,
    _ r: R,
    _ f: F,
    _ k: K,
    _ c: C,
    _ v: V,
    _ t: T
) { branchNumber(.greaterOrEqual, isNegated: true, s, pc, r, f, k, c, v, t) }

@inline(__always)
private func runJumpIfStrictlyEqual(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    branchEqual(UnsafePointer(pc.register(2, r)), isNegated: false, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runJumpIfStrictlyNotEqual(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    branchEqual(UnsafePointer(pc.register(2, r)), isNegated: true, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runJumpIfStrictlyEqualNumber(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    branchEqual(pc.constant(2, k), isNegated: false, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runJumpIfStrictlyNotEqualNumber(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T)
{ branchEqual(pc.constant(2, k), isNegated: true, s, pc, r, f, k, c, v, t) }

@inline(__always)
private func runJumpIfNotUndefined(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    next(s, pc + (pc.register(1, r).isUndefined ? 3 : Int(pc[2])), r, f, k, c, v, t)
}

// The conversion to an integer keeps this one out of the function that the table holds.
private func runSwitch(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let tables = frame(f).pointee.code._withUnsafeGuaranteedRef {
        UnsafePointer(unsafeDowncast($0, to: JSBytecode.self).jumpTables.start)
    }
    next(s, pc + pc.switchDistance(pc.register(1, r), tables), r, f, k, c, v, t)
}

@inline(__always)
private func runLoop(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let remaining = state(s).pointee.stepsRemaining
    let steps = Int(pc[2])
    // Otherwise the charge reaches the next poll or the end of the budget.
    guard remaining & 63 >= steps else { return runSlowly(s, pc, r, f, k, c, v, t) }
    state(s).pointee.stepsRemaining = remaining &- steps
    next(s, pc + Int(pc[1]), r, f, k, c, v, t)
}

// MARK: Variables

@inline(__always)
private func runGetVariable(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let cache = pc.environmentCache(2, v)
    guard let binding = cache.fixedBinding(from: frame(f)), binding.isReadable else {
        if let value = cache.importedStorage(from: frame(f).pointee.scope) {
            return copy(value, to: pc.register(1, r), s, pc + 3, r, f, k, c, v, t)
        }
        guard let value = cache.globalStorage(from: frame(f), state(s)) else {
            return runFrequentSlowly(s, pc, r, f, k, c, v, t)
        }
        return copy(value, to: pc.register(1, r), s, pc + 3, r, f, k, c, v, t)
    }
    copy(UnsafePointer(binding.valueStorage), to: pc.register(1, r), s, pc + 3, r, f, k, c, v, t)
}

@inline(__always)
private func runGetCallVariable(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let cache = pc.environmentCache(3, v)
    let receiver = pc.register(2, r)
    if let binding = cache.fixedBinding(from: frame(f)), binding.isReadable {
        if receiver.isPlain {
            receiver.setUndefined()
            return copy(
                UnsafePointer(binding.valueStorage),
                to: pc.register(1, r),
                s,
                pc + 4,
                r,
                f,
                k,
                c,
                v,
                t
            )
        }
        return runSlowly(s, pc, r, f, k, c, v, t)
    }
    if let value = cache.globalStorage(from: frame(f), state(s)) {
        if receiver.isPlain {
            receiver.setUndefined()
            return copy(value, to: pc.register(1, r), s, pc + 4, r, f, k, c, v, t)
        }
        return runSlowly(s, pc, r, f, k, c, v, t)
    }
    return runSlowly(s, pc, r, f, k, c, v, t)
}

private let instanceOfPrototypePacked = "prototype".packedASCII.unsafelyUnwrapped

/// Zero-ARC fast path for ordinary `instanceof`: walks both prototype chains using unretained
/// `Unmanaged<JSObject>` pointers and reads `constructor.prototype` via `ownDataSlot`.
/// Returns `1` for true, `0` for false, or `-1` when the general slow path must run.
@inline(__always)
private func tryOrdinaryInstanceOfUnretained(
    _ value: Unmanaged<JSObject>,
    _ constructor: Unmanaged<JSObject>,
    functionPrototype: Unmanaged<JSObject>
) -> Int8 {
    let functionProtoOpaque = functionPrototype.toOpaque()
    let expectedOpaque: UnsafeMutableRawPointer? = constructor._withUnsafeGuaranteedRef { ctor in
        guard !ctor.isProxy, ctor.isCallable, ctor.hostProperties?.value == nil,
            !ctor.shape.flags.contains(.hasSymbols)
        else { return nil }
        if let native = ctor.asFunction?.native, case .bound = native.callee { return nil }
        var meta = ctor.prototypeRef
        var metaRemaining = 8
        while let current = meta {
            if current.toOpaque() == functionProtoOpaque { break }
            let ok = current._withUnsafeGuaranteedRef { obj -> Bool in
                guard metaRemaining > 0, !obj.isProxy, obj.hostProperties?.value == nil,
                    !obj.shape.flags.contains(.hasSymbols)
                else { return false }
                metaRemaining -= 1
                meta = obj.prototypeRef
                return true
            }
            guard ok else { return nil }
        }
        guard meta?.toOpaque() == functionProtoOpaque,
            !functionPrototype._withUnsafeGuaranteedRef({ $0.isProxy }),
            let slot = ctor.ownDataSlot(packed: instanceOfPrototypePacked)
        else { return nil }
        let source = ctor.cachedStorage(at: slot)
        guard source.isObject else { return nil }
        return source.knownObject.toOpaque()
    }
    guard let expectedOpaque else { return -1 }
    return value._withUnsafeGuaranteedRef { obj in
        guard !obj.isProxy else { return -1 }
        var current = obj.prototypeRef
        var remaining = 128
        while let candidate = current {
            if candidate.toOpaque() == expectedOpaque { return 1 }
            let ok = candidate._withUnsafeGuaranteedRef { proto -> Bool in
                guard remaining > 0, !proto.isProxy else { return false }
                remaining -= 1
                current = proto.prototypeRef
                return true
            }
            guard ok else { return -1 }
        }
        return 0
    }
}

@inline(__always)
private func runInstanceOf(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let left = pc.register(2, r)
    let right = pc.register(3, r)
    let target = pc.register(1, r)
    guard left.isObject, right.isObject else {
        return runSlowly(s, pc, r, f, k, c, v, t)
    }
    let interpreter = state(s).pointee.interpreter.unsafelyUnwrapped
    let functionPrototype = interpreter._withUnsafeGuaranteedRef {
        Unmanaged.passUnretained($0.functionPrototype)
    }
    let hit = tryOrdinaryInstanceOfUnretained(
        left.knownObject,
        right.knownObject,
        functionPrototype: functionPrototype
    )
    guard hit >= 0 else { return runSlowly(s, pc, r, f, k, c, v, t) }
    guard target.isPlain else { return runStoreBoolean4(s, pc, f, target, hit != 0) }
    target.setBoolean(hit != 0)
    next(s, pc + 4, r, f, k, c, v, t)
}

@inline(never)
private func runStoreBoolean4(
    _ s: S,
    _ pc: PC,
    _ f: F,
    _ target: UnsafeMutablePointer<JSValue>,
    _ value: Bool
) {
    target.end()
    target.setBoolean(value)
    resume(s, pc + 4, frame(f))
}

@inline(never)
private func chargeProxySteps(
    _ state: UnsafeMutablePointer<JSInterpreter.ExecutionState>,
    _ frame: JSFramePointer,
    _ pc: UnsafePointer<Int32>,
    _ steps: Int
) -> Bool {
    frame.pointee.instruction = pc
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped
    do {
        try interpreter._withUnsafeGuaranteedRef { try $0.step(count: steps) }
        return true
    } catch {
        return false
    }
}

@inline(__always)
private func resolveProxyGetTrap(_ object: Unmanaged<JSObject>) -> JSObject.ResolvedPlainProxyTrap? {
    object._withUnsafeGuaranteedRef { $0.resolvePlainProxyGetTrap() }
}

@inline(__always)
private func resolveProxySetTrap(_ object: Unmanaged<JSObject>) -> JSObject.ResolvedPlainProxyTrap? {
    object._withUnsafeGuaranteedRef { $0.resolvePlainProxySetTrap() }
}

@inline(__always)
private func resolveProxyHasTrap(_ object: Unmanaged<JSObject>) -> JSObject.ResolvedPlainProxyTrap? {
    object._withUnsafeGuaranteedRef { $0.resolvePlainProxyHasTrap() }
}

@inline(__always)
private func hasOwnPackedProperty(_ object: Unmanaged<JSObject>, _ packed: PackedASCII) -> Bool {
    object._withUnsafeGuaranteedRef {
        $0.hostProperties?.lazy == nil && $0.storesName(packed) && $0.shape.index(packed: packed) != nil
    }
}

@inline(__always)
private func loadElementString(
    _ object: Unmanaged<JSObject>,
    _ packed: PackedASCII
) -> UnsafeMutablePointer<JSValue>? {
    object._withUnsafeGuaranteedRef { object in
        guard object.hostProperties?.value == nil, let slot = object.ownDataSlot(packed: packed) else {
            return nil
        }
        return object.cachedStorage(at: slot)
    }
}

@inline(__always)
private func storeElementString(
    _ object: Unmanaged<JSObject>,
    _ packed: PackedASCII,
    _ value: UnsafePointer<JSValue>
) -> Bool {
    object._withUnsafeGuaranteedRef { $0.replaceOwnWritableData(packed: packed, from: value) }
}

@inline(__always)
private func runIsIn(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let right = pc.register(3, r)
    guard right.isObject else { return runSlowly(s, pc, r, f, k, c, v, t) }
    if right.knownObject._withUnsafeGuaranteedRef({ $0.isProxy }) {
        return runIsInProxy(s, pc, r, f, k, c, v, t)
    }
    return runIsInOrdinary(s, pc, r, f, k, c, v, t)
}

@inline(never)
private func runIsInOrdinary(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let left = pc.register(2, r)
    let right = pc.register(3, r)
    if let packed = left.words.pointee.inlinePackedASCII,
        hasOwnPackedProperty(right.knownObject, packed)
    {
        let target = pc.register(1, r)
        guard target.isPlain else { return runStoreBoolean4(s, pc, f, target, true) }
        target.setBoolean(true)
        return next(s, pc + 4, r, f, k, c, v, t)
    }
    return runSlowly(s, pc, r, f, k, c, v, t)
}

@inline(never)
private func runIsInProxy(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let left = pc.register(2, r)
    guard left.words.pointee.tag == JSValueWords.stringTag else {
        return runSlowly(s, pc, r, f, k, c, v, t)
    }
    let right = pc.register(3, r)
    guard let resolved = resolveProxyHasTrap(right.knownObject) else {
        return runSlowly(s, pc, r, f, k, c, v, t)
    }
    let code = resolved.code
    let state = state(s)
    let depth = state.pointee.callDepth
    let remaining = state.pointee.stepsRemaining
    let steps = code.entrySteps &+ 3
    let saved = state.pointee.frameStack.top
    let window = saved + 1
    let registers = window - JSBytecode.functionRegister
    let end = registers + code.registerCount
    guard depth < state.pointee.maximumCallDepth,
        state.pointee.frameStack.holdsRegisters(upTo: end),
        let entered = state.pointee.frameStack.openFrame
    else { return runSlowly(s, pc, r, f, k, c, v, t) }
    if remaining & 63 >= steps {
        state.pointee.stepsRemaining = remaining &- steps
    } else if !chargeProxySteps(state, frame(f), pc, steps) {
        return runSlowly(s, pc, r, f, k, c, v, t)
    }
    frame(f).pointee.instruction = pc
    saved.initialize(to: .object(resolved.target.takeUnretainedValue()))
    window.initialize(to: .object(resolved.trap.takeUnretainedValue()))
    if code.needsReceiver {
        (window + 1).initialize(to: .object(resolved.handler.takeUnretainedValue()))
    } else {
        (window + 1).setUndefined()
    }
    let paramCount = code.parameterCount
    var register = registers
    if paramCount > 0 {
        register.initialize(to: .object(resolved.target.takeUnretainedValue()))
        register += 1
        if paramCount > 1 {
            if left.words.pointee.isReferenceFree {
                register.words.pointee = left.words.pointee
            } else {
                register.initialize(to: left.pointee)
            }
            register += 1
        }
    }
    while register < end {
        register.setUndefined()
        register += 1
    }
    state.pointee.frameStack.top = end
    entered.start(
        code,
        at: code.words,
        registers: registers,
        scope: resolved.trap._withUnsafeGuaranteedRef { $0.closureToEnter },
        flags: .isProxyHas,
        callerIsStrict: state.pointee.strict,
        callerStep: 4,
        callerTop: saved,
        result: pc.register(1, r),
        caller: frame(f),
        sourceDepth: state.pointee.sourceDepth
    )
    state.pointee.frameStack.enter(entered)
    state.pointee.callDepth = depth &+ 1
    state.pointee.strict = code.strict
    state.pointee.frame = entered
    let (constants, readCaches, variables, first) = code.tables
    next(
        s,
        first,
        UnsafeMutableRawPointer(registers),
        UnsafeMutableRawPointer(entered),
        constants,
        readCaches,
        variables,
        t
    )
}

@inline(__always)
private func runSetVariable(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let cache = pc.environmentCache(1, v)
    guard let binding = cache.fixedBinding(from: frame(f)), binding.isWritable else {
        // A store of plain data over plain data in the global object counts no reference and registers
        // nothing.
        let source = pc.register(2, r)
        guard source.isPlain, let target = cache.globalWriteStorage(from: frame(f), state(s)), target.isPlain
        else { return runFrequentSlowly(s, pc, r, f, k, c, v, t) }
        target.words.pointee = source.words.pointee
        return next(s, pc + 3, r, f, k, c, v, t)
    }
    copy(UnsafePointer(pc.register(2, r)), to: binding.valueStorage, s, pc + 3, r, f, k, c, v, t)
}

@inline(__always)
private func runResolveVariable(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let target = pc.register(1, r)
    let cache = pc.environmentCache(2, v)
    guard let binding = cache.fixedBinding(from: frame(f)), binding.isReadable else {
        // A data property of the global object itself is the reference `true`.
        guard cache.globalStorage(from: frame(f), state(s)) != nil else {
            return runSlowly(s, pc, r, f, k, c, v, t)
        }
        guard target.isPlain else { return runClearingTarget(s, pc, r, f, k, c, v, t) }
        target.setBoolean(true)
        return next(s, pc + 3, r, f, k, c, v, t)
    }
    guard target.isPlain else { return runClearingTarget(s, pc, r, f, k, c, v, t) }
    target.setNull()
    next(s, pc + 3, r, f, k, c, v, t)
}

@inline(__always)
private func runResolveAndGetVariable(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let reference = pc.register(2, r)
    let cache = pc.environmentCache(3, v)
    guard reference.isPlain else { return runSlowly(s, pc, r, f, k, c, v, t) }
    guard let binding = cache.fixedBinding(from: frame(f)), binding.isReadable else {
        guard let value = cache.globalStorage(from: frame(f), state(s)) else {
            return runSlowly(s, pc, r, f, k, c, v, t)
        }
        reference.setBoolean(true)
        return copy(value, to: pc.register(1, r), s, pc + 4, r, f, k, c, v, t)
    }
    reference.setNull()
    copy(UnsafePointer(binding.valueStorage), to: pc.register(1, r), s, pc + 4, r, f, k, c, v, t)
}

@inline(__always)
private func runSetResolvedVariable(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let reference = pc.register(2, r)
    let cache = pc.environmentCache(1, v)
    guard reference.isNullish, let binding = cache.fixedBinding(from: frame(f)), binding.isWritable else {
        // The reference `true` is the global object, which takes plain data over plain data here.
        let source = pc.register(3, r)
        guard reference.isBoolean, source.isPlain,
            let target = cache.globalWriteStorage(from: frame(f), state(s)), target.isPlain
        else { return runSlowly(s, pc, r, f, k, c, v, t) }
        target.words.pointee = source.words.pointee
        return next(s, pc + 4, r, f, k, c, v, t)
    }
    copy(UnsafePointer(pc.register(3, r)), to: binding.valueStorage, s, pc + 4, r, f, k, c, v, t)
}

@inline(__always)
private func runInitializeVariable(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    guard let binding = pc.environmentCache(1, v).fixedBinding(from: frame(f)) else {
        return runSlowly(s, pc, r, f, k, c, v, t)
    }
    // Nothing reads the binding before the value is there.
    binding.initialize()
    copy(UnsafePointer(pc.register(2, r)), to: binding.valueStorage, s, pc + 3, r, f, k, c, v, t)
}

@inline(__always)
private func runIncrementVariable(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let target = pc.register(1, r)
    let cache = pc.environmentCache(2, v)
    guard let binding = cache.fixedBinding(from: frame(f)), binding.isWritable, binding.valueStorage.isNumber
    else {
        // A number that the global object holds as writable data.
        guard let storage = cache.globalWriteStorage(from: frame(f), state(s)), storage.isNumber else {
            return runSlowly(s, pc, r, f, k, c, v, t)
        }
        guard target.isPlain else { return runClearingTarget(s, pc, r, f, k, c, v, t) }
        let number = storage.number
        storage.words.pointee.payload = number + 1
        target.setNumber(number + 1)
        return next(s, pc + 3, r, f, k, c, v, t)
    }
    guard target.isPlain else { return runClearingTarget(s, pc, r, f, k, c, v, t) }
    let number = binding.valueStorage.number + 1
    binding.valueStorage.words.pointee.payload = number
    target.setNumber(number)
    next(s, pc + 3, r, f, k, c, v, t)
}

@inline(__always)
private func runPostIncrementVariable(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let target = pc.register(1, r)
    let cache = pc.environmentCache(2, v)
    guard let binding = cache.fixedBinding(from: frame(f)), binding.isWritable, binding.valueStorage.isNumber
    else {
        // A number that the global object holds as writable data.
        guard let storage = cache.globalWriteStorage(from: frame(f), state(s)), storage.isNumber else {
            return runSlowly(s, pc, r, f, k, c, v, t)
        }
        guard target.isPlain else { return runClearingTarget(s, pc, r, f, k, c, v, t) }
        let number = storage.number
        storage.words.pointee.payload = number + 1
        target.setNumber(number)
        return next(s, pc + 3, r, f, k, c, v, t)
    }
    guard target.isPlain else { return runClearingTarget(s, pc, r, f, k, c, v, t) }
    let number = binding.valueStorage.number
    binding.valueStorage.words.pointee.payload = number + 1
    target.setNumber(number)
    next(s, pc + 3, r, f, k, c, v, t)
}

// MARK: Members

@inline(__always)
private func runGetNamed(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let object = pc.register(2, r)
    guard object.isObject else { return runFrequentSlowly(s, pc, r, f, k, c, v, t) }
    let cache = pc.readCache(4, c)
    if object.shapeID == cache.pointee.ownShape {
        let source = object.cachedStorage(at: cache.pointee.ownSlot)
        return copy(UnsafePointer(source), to: pc.register(1, r), s, pc + 5, r, f, k, c, v, t)
    }
    if let source = JSReadCache.inheritedData(cache, of: object.knownObject) {
        return copy(UnsafePointer(source), to: pc.register(1, r), s, pc + 5, r, f, k, c, v, t)
    }
    if JSReadCache.isFirstAbsent(cache, of: object.knownObject) {
        let target = pc.register(1, r)
        if target.isPlain {
            target.setUndefined()
            return next(s, pc + 5, r, f, k, c, v, t)
        }
        return runStoreUndefined5(s, pc, r, f, k, c, v, t)
    }
    if cache.pointee.hasEntries {
        return runGetNamedOther(s, pc, r, f, k, c, v, t)
    }
    if object.knownObject._withUnsafeGuaranteedRef({ $0.isProxy }) {
        return runGetNamedProxy(s, pc, r, f, k, c, v, t)
    }
    return runFrequentSlowly(s, pc, r, f, k, c, v, t)
}

@inline(never)
private func runGetNamedProxy(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let object = pc.register(2, r)
    guard let resolved = resolveProxyGetTrap(object.knownObject) else {
        return runFrequentSlowly(s, pc, r, f, k, c, v, t)
    }
    let code = resolved.code
    let state = state(s)
    let depth = state.pointee.callDepth
    let remaining = state.pointee.stepsRemaining
    let steps = code.entrySteps &+ 3
    let saved = state.pointee.frameStack.top
    let window = saved + 1
    let registers = window - JSBytecode.functionRegister
    let end = registers + code.registerCount
    guard depth < state.pointee.maximumCallDepth,
        state.pointee.frameStack.holdsRegisters(upTo: end),
        let entered = state.pointee.frameStack.openFrame
    else { return runFrequentSlowly(s, pc, r, f, k, c, v, t) }
    if remaining & 63 >= steps {
        state.pointee.stepsRemaining = remaining &- steps
    } else if !chargeProxySteps(state, frame(f), pc, steps) {
        return runFrequentSlowly(s, pc, r, f, k, c, v, t)
    }
    frame(f).pointee.instruction = pc
    saved.initialize(to: .object(resolved.target.takeUnretainedValue()))
    window.initialize(to: .object(resolved.trap.takeUnretainedValue()))
    if code.needsReceiver {
        (window + 1).initialize(to: .object(resolved.handler.takeUnretainedValue()))
    } else {
        (window + 1).setUndefined()
    }
    let paramCount = code.parameterCount
    var register = registers
    if paramCount > 0 {
        register.initialize(to: .object(resolved.target.takeUnretainedValue()))
        register += 1
        if paramCount > 1 {
            let namePtr = frame(f).pointee.code._withUnsafeGuaranteedRef { $0.names[pc[3]] }
            let keyPtr = UnsafePointer(namePtr.pointer(to: \.value).unsafelyUnwrapped)
            if keyPtr.words.pointee.isReferenceFree {
                register.words.pointee = keyPtr.words.pointee
            } else {
                register.initialize(to: keyPtr.pointee)
            }
            register += 1
            if paramCount > 2 {
                _ = object.knownObject.retain()
                register.words.pointee = object.words.pointee
                register += 1
            }
        }
    }
    while register < end {
        register.setUndefined()
        register += 1
    }
    state.pointee.frameStack.top = end
    entered.start(
        code,
        at: code.words,
        registers: registers,
        scope: resolved.trap._withUnsafeGuaranteedRef { $0.closureToEnter },
        flags: .isProxyGet,
        callerIsStrict: state.pointee.strict,
        callerStep: UInt8(JSBytecode.getNamedLength),
        callerTop: saved,
        result: pc.register(1, r),
        caller: frame(f),
        sourceDepth: state.pointee.sourceDepth
    )
    state.pointee.frameStack.enter(entered)
    state.pointee.callDepth = depth &+ 1
    state.pointee.strict = code.strict
    state.pointee.frame = entered
    let (constants, readCaches, variables, first) = code.tables
    next(
        s,
        first,
        UnsafeMutableRawPointer(registers),
        UnsafeMutableRawPointer(entered),
        constants,
        readCaches,
        variables,
        t
    )
}

/// Clears a non-plain destination register to `undefined` and advances past a 5-word property read.
@inline(never)
private func runStoreUndefined5(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let target = pc.register(1, r)
    target.end()
    target.setUndefined()
    resume(s, pc + 5, frame(f))
}

/// Handles cached getters and polymorphic 2nd–4th entries of `getNamed` / `getLength` without leaving the
/// bytecode dispatch loop.
@inline(never)
private func runGetNamedOther(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let object = pc.register(2, r)
    let cache = pc.readCache(4, c)
    guard let hit = JSReadCache.findEntry(cache, of: object.knownObject) else {
        if object.knownObject._withUnsafeGuaranteedRef({ $0.isProxy }) {
            return runGetNamedProxy(s, pc, r, f, k, c, v, t)
        }
        return runFrequentSlowly(s, pc, r, f, k, c, v, t)
    }
    switch hit.kind {
    case .data:
        let source = hit.holder._withUnsafeGuaranteedRef { $0.cachedStorage(at: hit.slot) }
        return copy(UnsafePointer(source), to: pc.register(1, r), s, pc + 5, r, f, k, c, v, t)
    case .absent:
        let target = pc.register(1, r)
        if !target.isPlain { target.end() }
        target.setUndefined()
        return resume(s, pc + 5, frame(f))
    case .getter:
        let getter = hit.holder._withUnsafeGuaranteedRef { $0.cachedStorage(at: hit.slot) }
        if getter.isUndefined {
            let target = pc.register(1, r)
            if !target.isPlain { target.end() }
            target.setUndefined()
            return resume(s, pc + 5, frame(f))
        }
        guard getter.isObject else { return runFrequentSlowly(s, pc, r, f, k, c, v, t) }
        if let code = getter.knownObject._withUnsafeGuaranteedRef({ $0.codeToEnter }), code.isPlainGetter {
            let state = state(s)
            let depth = state.pointee.callDepth
            let remaining = state.pointee.stepsRemaining
            let steps = code.entrySteps &+ 2
            let window = state.pointee.frameStack.top
            let registers = window - JSBytecode.functionRegister
            let end = registers + code.registerCount
            guard depth < state.pointee.maximumCallDepth, remaining & 63 >= steps,
                state.pointee.frameStack.holdsRegisters(upTo: end),
                let entered = state.pointee.frameStack.openFrame
            else { return runFrequentSlowly(s, pc, r, f, k, c, v, t) }
            // Nothing can fail from here on.
            state.pointee.stepsRemaining = remaining &- steps
            frame(f).pointee.instruction = pc
            _ = getter.knownObject.retain()
            window.words.pointee = getter.words.pointee
            _ = object.knownObject.retain()
            (window + 1).words.pointee = object.words.pointee
            var register = registers
            while register < end {
                register.setUndefined()
                register += 1
            }
            state.pointee.frameStack.top = end
            entered.start(
                code,
                at: code.words,
                registers: registers,
                scope: getter.knownObject._withUnsafeGuaranteedRef { $0.closureToEnter },
                flags: .isGetter,
                callerIsStrict: state.pointee.strict,
                callerStep: UInt8(JSBytecode.getNamedLength),
                callerTop: window,
                result: pc.register(1, r),
                caller: frame(f),
                sourceDepth: state.pointee.sourceDepth
            )
            state.pointee.frameStack.enter(entered)
            state.pointee.callDepth = depth &+ 1
            state.pointee.strict = code.strict
            state.pointee.frame = entered
            let (constants, readCaches, variables, first) = code.tables
            return next(
                s,
                first,
                UnsafeMutableRawPointer(registers),
                UnsafeMutableRawPointer(entered),
                constants,
                readCaches,
                variables,
                t
            )
        }
        if let direct = getter.knownObject._withUnsafeGuaranteedRef({ $0.directBody }),
            callGetterDirectly(
                direct,
                getter.words.pointee,
                object.words.pointee,
                pc.register(1, r),
                state(s)
            )
        {
            return resume(s, pc + 5, frame(f))
        }
        return runFrequentSlowly(s, pc, r, f, k, c, v, t)
    case .none:
        return runFrequentSlowly(s, pc, r, f, k, c, v, t)
    }
}

@inline(__always)
private func runGetLength(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let object = pc.register(2, r)
    guard object.isObject else { return runFrequentSlowly(s, pc, r, f, k, c, v, t) }
    if let length = object.arrayLength {
        let target = pc.register(1, r)
        // The register for the length often holds the array itself.
        guard target.isPlain else { return runGetLengthOver(s, pc, r, f, k, c, v, t) }
        target.setNumber(Double(length))
        return next(s, pc + 5, r, f, k, c, v, t)
    }
    let cache = pc.readCache(4, c)
    if object.shapeID == cache.pointee.ownShape {
        let source = object.cachedStorage(at: cache.pointee.ownSlot)
        return copy(UnsafePointer(source), to: pc.register(1, r), s, pc + 5, r, f, k, c, v, t)
    }
    if cache.pointee.hasEntries { return runGetNamedOther(s, pc, r, f, k, c, v, t) }
    if object.knownObject._withUnsafeGuaranteedRef({ $0.isProxy }) {
        return runGetNamedProxy(s, pc, r, f, k, c, v, t)
    }
    return runFrequentSlowly(s, pc, r, f, k, c, v, t)
}

/// Stores the length of an array in a register whose value has to end, which can be the array.
@inline(never)
private func runGetLengthOver(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let target = pc.register(1, r)
    guard let length = pc.register(2, r).arrayLength else {
        return runFrequentSlowly(s, pc, r, f, k, c, v, t)
    }
    target.clear()
    target.setNumber(Double(length))
    resume(s, pc + 5, frame(f))
}

@inline(__always)
private func runSetNamed(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let object = pc.register(1, r)
    let source = pc.register(3, r)
    guard object.isObject else { return runFrequentSlowly(s, pc, r, f, k, c, v, t) }
    let cache = pc.writeCache(4, writeCaches(of: frame(f)))
    guard object.shapeID == cache.pointee.ownShape else {
        if cache.pointee.hasEntries { return runSetNamedOther(s, pc, r, f, k, c, v, t) }
        if object.knownObject._withUnsafeGuaranteedRef({ $0.isProxy }) {
            return runSetNamedProxy(s, pc, r, f, k, c, v, t)
        }
        return runFrequentSlowly(s, pc, r, f, k, c, v, t)
    }
    let target = object.cachedStorage(at: cache.pointee.ownSlot)
    if source.isPlain, target.isPlain {
        // A store of plain data over plain data counts no reference and registers nothing.
        target.words.pointee = source.words.pointee
        next(s, pc + 5, r, f, k, c, v, t)
        return
    }
    // Overwriting non-object storage with a non-object value (e.g. string over string) cannot affect
    // object-reference tracking (`holdsObjects`).
    guard !source.isObject, !target.isObject else {
        return runFrequentSlowly(s, pc, r, f, k, c, v, t)
    }
    return runSetNamedNonObject(s, pc, r, f, k, c, v, t, target: target, source: source)
}

@inline(never)
private func runSetNamedNonObject(
    _ s: S,
    _ pc: PC,
    _ r: R,
    _ f: F,
    _ k: K,
    _ c: C,
    _ v: V,
    _ t: T,
    target: UnsafeMutablePointer<JSValue>,
    source: UnsafeMutablePointer<JSValue>
) {
    target.store(source.pointee)
    resume(s, pc + 5, frame(f))
}

@inline(never)
private func runSetNamedProxy(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let object = pc.register(1, r)
    guard let resolved = resolveProxySetTrap(object.knownObject) else {
        return runFrequentSlowly(s, pc, r, f, k, c, v, t)
    }
    let code = resolved.code
    let state = state(s)
    let depth = state.pointee.callDepth
    let remaining = state.pointee.stepsRemaining
    let steps = code.entrySteps &+ 3
    let saved = state.pointee.frameStack.top
    let window = saved + 1
    let registers = window - JSBytecode.functionRegister
    let end = registers + code.registerCount
    guard depth < state.pointee.maximumCallDepth,
        state.pointee.frameStack.holdsRegisters(upTo: end),
        let entered = state.pointee.frameStack.openFrame
    else { return runFrequentSlowly(s, pc, r, f, k, c, v, t) }
    if remaining & 63 >= steps {
        state.pointee.stepsRemaining = remaining &- steps
    } else if !chargeProxySteps(state, frame(f), pc, steps) {
        return runFrequentSlowly(s, pc, r, f, k, c, v, t)
    }
    frame(f).pointee.instruction = pc
    saved.initialize(to: .object(resolved.target.takeUnretainedValue()))
    window.initialize(to: .object(resolved.trap.takeUnretainedValue()))
    if code.needsReceiver {
        (window + 1).initialize(to: .object(resolved.handler.takeUnretainedValue()))
    } else {
        (window + 1).setUndefined()
    }
    let paramCount = code.parameterCount
    var register = registers
    if paramCount > 0 {
        register.initialize(to: .object(resolved.target.takeUnretainedValue()))
        register += 1
        if paramCount > 1 {
            let namePtr = frame(f).pointee.code._withUnsafeGuaranteedRef { $0.names[pc[2]] }
            let keyPtr = UnsafePointer(namePtr.pointer(to: \.value).unsafelyUnwrapped)
            if keyPtr.words.pointee.isReferenceFree {
                register.words.pointee = keyPtr.words.pointee
            } else {
                register.initialize(to: keyPtr.pointee)
            }
            register += 1
            if paramCount > 2 {
                let source = pc.register(3, r)
                if source.words.pointee.isReferenceFree {
                    register.words.pointee = source.words.pointee
                } else if source.isObject {
                    _ = source.knownObject.retain()
                    register.words.pointee = source.words.pointee
                } else {
                    register.initialize(to: source.pointee)
                }
                register += 1
                if paramCount > 3 {
                    _ = object.knownObject.retain()
                    register.words.pointee = object.words.pointee
                    register += 1
                }
            }
        }
    }
    while register < end {
        register.setUndefined()
        register += 1
    }
    state.pointee.frameStack.top = end
    entered.start(
        code,
        at: code.words,
        registers: registers,
        scope: resolved.trap._withUnsafeGuaranteedRef { $0.closureToEnter },
        flags: .isProxySet,
        callerIsStrict: state.pointee.strict,
        callerStep: 5,
        callerTop: saved,
        result: window,
        caller: frame(f),
        sourceDepth: state.pointee.sourceDepth
    )
    state.pointee.frameStack.enter(entered)
    state.pointee.callDepth = depth &+ 1
    state.pointee.strict = code.strict
    state.pointee.frame = entered
    let (constants, readCaches, variables, first) = code.tables
    next(
        s,
        first,
        UnsafeMutableRawPointer(registers),
        UnsafeMutableRawPointer(entered),
        constants,
        readCaches,
        variables,
        t
    )
}

@inline(never)
private func tryAddNamedProperty(
    _ object: Unmanaged<JSObject>,
    _ source: UnsafeMutablePointer<JSValue>,
    _ cache: UnsafeMutablePointer<JSWriteCache>,
    _ generation: UInt32
) -> Bool {
    object._withUnsafeGuaranteedRef { obj in
        JSWriteCache.firstMatch(cache, obj.shapeID) { entry -> Bool? in
            guard entry.pointee.kind == .add,
                entry.pointee.generation == generation,
                let next = entry.pointee.next,
                let end = obj.end(of: JSWriteEntry.hops(of: entry), depth: entry.pointee.depth),
                !entry.pointee.endsChain || end._withUnsafeGuaranteedRef({ $0.prototypeRef == nil })
            else { return nil }
            next._withUnsafeGuaranteedRef { obj.appendCached(source.pointee, reaching: $0) }
            return true
        } ?? false
    }
}

@inline(never)
private func runSetNamedOther(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let object = pc.register(1, r)
    let source = pc.register(3, r)
    let cache = pc.writeCache(4, writeCaches(of: frame(f)))
    let generation = state(s).pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef {
        $0.realm.shapes.generation.pointee
    }
    if tryAddNamedProperty(object.knownObject, source, cache, generation) {
        return resume(s, pc + 5, frame(f))
    }
    guard let setter = JSWriteCache.findSetter(cache, of: object.knownObject),
        let code = setter._withUnsafeGuaranteedRef({ $0.codeToEnter }),
        code.isPlainGetter
    else {
        if object.knownObject._withUnsafeGuaranteedRef({ $0.isProxy }) {
            return runSetNamedProxy(s, pc, r, f, k, c, v, t)
        }
        return runFrequentSlowly(s, pc, r, f, k, c, v, t)
    }
    let state = state(s)
    let depth = state.pointee.callDepth
    let remaining = state.pointee.stepsRemaining
    let steps = code.entrySteps &+ 2
    let window = state.pointee.frameStack.top
    let registers = window - JSBytecode.functionRegister
    let end = registers + code.registerCount
    guard depth < state.pointee.maximumCallDepth, remaining & 63 >= steps,
        state.pointee.frameStack.holdsRegisters(upTo: end),
        let entered = state.pointee.frameStack.openFrame
    else { return runFrequentSlowly(s, pc, r, f, k, c, v, t) }
    // Nothing can fail from here on.
    state.pointee.stepsRemaining = remaining &- steps
    frame(f).pointee.instruction = pc
    window.initialize(to: .object(setter.takeUnretainedValue()))
    _ = object.knownObject.retain()
    (window + 1).words.pointee = object.words.pointee
    var register = registers
    if code.parameterCount > 0 {
        if source.isPlain {
            register.words.pointee = source.words.pointee
        } else {
            register.initialize(to: source.pointee)
        }
        register += 1
    }
    while register < end {
        register.setUndefined()
        register += 1
    }
    state.pointee.frameStack.top = end
    entered.start(
        code,
        at: code.words,
        registers: registers,
        scope: setter._withUnsafeGuaranteedRef { $0.closureToEnter },
        flags: .isSetter,
        callerIsStrict: state.pointee.strict,
        callerStep: 5,
        callerTop: window,
        result: window,
        caller: frame(f),
        sourceDepth: state.pointee.sourceDepth
    )
    state.pointee.frameStack.enter(entered)
    state.pointee.callDepth = depth &+ 1
    state.pointee.strict = code.strict
    state.pointee.frame = entered
    let (constants, readCaches, variables, first) = code.tables
    return next(
        s,
        first,
        UnsafeMutableRawPointer(registers),
        UnsafeMutableRawPointer(entered),
        constants,
        readCaches,
        variables,
        t
    )
}

/// The storage of the data that belongs to a private name, if the object has the shape of the last one.
@_transparent
private func privateStorage(
    _ object: UnsafeMutablePointer<JSValue>,
    _ place: JSRememberedSlot
) -> UnsafeMutablePointer<JSValue>? {
    object.shapeID == place.shape ? object.cachedStorage(at: place.slot) : nil
}

@inline(__always)
private func runGetPrivate(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let object = pc.register(2, r)
    let cache = pc.environmentCache(3, v)
    guard object.isObject, let binding = cache.fixedBinding(from: frame(f)),
        let source = privateStorage(object, cache.privatePlace(binding))
    else { return runPrivateSlowly(s, pc, r, f, k, c, v, t) }
    copy(UnsafePointer(source), to: pc.register(1, r), s, pc + 4, r, f, k, c, v, t)
}

@inline(__always)
private func runSetPrivate(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let object = pc.register(1, r)
    let source = pc.register(3, r)
    let cache = pc.environmentCache(2, v)
    // A store of plain data over plain data counts no reference and registers nothing.
    guard object.isObject, source.isPlain, let binding = cache.fixedBinding(from: frame(f)),
        let target = privateStorage(object, cache.privateFieldPlace(binding)), target.isPlain
    else { return runPrivateSlowly(s, pc, r, f, k, c, v, t) }
    target.words.pointee = source.words.pointee
    next(s, pc + 4, r, f, k, c, v, t)
}

@inline(__always)
private func runHasPrivate(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let object = pc.register(2, r)
    let target = pc.register(1, r)
    let cache = pc.environmentCache(3, v)
    guard object.isObject, target.isPlain, let binding = cache.fixedBinding(from: frame(f)),
        privateStorage(object, cache.privatePlace(binding)) != nil
    else { return runPrivateSlowly(s, pc, r, f, k, c, v, t) }
    target.setBoolean(true)
    next(s, pc + 4, r, f, k, c, v, t)
}

@inline(__always)
private func runGetElement(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let object = pc.register(2, r)
    let key = pc.register(3, r)
    guard object.isObject else { return runFrequentSlowly(s, pc, r, f, k, c, v, t) }
    if key.isNumber {
        guard let element = object.arrayElement(at: key.number) ?? object.argumentsElement(at: key.number)
        else { return runGetNumericElement(s, pc, r, f, k, c, v, t) }
        return copy(element, to: pc.register(1, r), s, pc + 4, r, f, k, c, v, t)
    }
    if key.words.pointee.tag == JSValueWords.stringTag {
        return runGetElementString(s, pc, r, f, k, c, v, t)
    }
    return runFrequentSlowly(s, pc, r, f, k, c, v, t)
}

@inline(never)
private func loadSparseIndex(
    _ object: Unmanaged<JSObject>,
    _ number: Double
) -> UnsafeMutablePointer<JSValue>? {
    guard number >= 0, number < 1_000_000 else { return nil }
    let index = Int(number)
    guard Double(index) == number, let packed = PackedASCII.integer(index) else { return nil }
    return object._withUnsafeGuaranteedRef { obj -> UnsafeMutablePointer<JSValue>? in
        guard obj.kind == .array || obj.kind == .ordinary, !obj.isProxy,
            obj.hostProperties?.value == nil,
            obj.kind != .array || index >= obj.elements.count,
            let propIndex = obj.shape.index(packed: packed)
        else { return nil }
        let property = obj.shape.property(at: propIndex)
        guard property.attributes.isData else { return nil }
        return obj.cachedStorage(at: property.slot)
    }
}

@inline(never)
private func loadTypedIndex(_ object: Unmanaged<JSObject>, _ index: Double) -> Double? {
    object._withUnsafeGuaranteedRef { object in
        guard !object.isProxy, let view = object.typedArray, let offset = view.offset(of: index) else {
            return nil
        }
        return view.ownedNumber(at: offset)
    }
}

/// Numeric indexing after dense elements and arguments. Typed arrays do not
/// need a string property key for their element storage.
@inline(never)
private func runGetNumericElement(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let object = pc.register(2, r).knownObject
    let index = pc.register(3, r).number
    if object._withUnsafeGuaranteedRef({ $0.kind == .typedArray }) {
        if let number = loadTypedIndex(object, index) {
            pc.register(1, r).store(.number(number))
            return next(s, pc + 4, r, f, k, c, v, t)
        }
    } else if let source = loadSparseIndex(object, index) {
        return copy(UnsafePointer(source), to: pc.register(1, r), s, pc + 4, r, f, k, c, v, t)
    }
    return runFrequentSlowly(s, pc, r, f, k, c, v, t)
}

@inline(never)
private func runGetElementString(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let object = pc.register(2, r)
    let key = pc.register(3, r)
    if let packed = key.words.pointee.inlinePackedASCII,
        let source = loadElementString(object.knownObject, packed)
    {
        return copy(UnsafePointer(source), to: pc.register(1, r), s, pc + 4, r, f, k, c, v, t)
    }
    return runFrequentSlowly(s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runSetElement(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let object = pc.register(1, r)
    let key = pc.register(2, r)
    guard object.isObject else { return runFrequentSlowly(s, pc, r, f, k, c, v, t) }
    if key.isNumber {
        guard object.storeArrayElement(at: key.number, UnsafePointer(pc.register(3, r)))
        else { return runFrequentSlowly(s, pc, r, f, k, c, v, t) }
        return next(s, pc + 4, r, f, k, c, v, t)
    }
    if key.words.pointee.tag == JSValueWords.stringTag {
        return runSetElementString(s, pc, r, f, k, c, v, t)
    }
    return runFrequentSlowly(s, pc, r, f, k, c, v, t)
}

@inline(never)
private func runSetElementString(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let object = pc.register(1, r)
    let key = pc.register(2, r)
    if let packed = key.words.pointee.inlinePackedASCII,
        storeElementString(object.knownObject, packed, UnsafePointer(pc.register(3, r)))
    {
        return next(s, pc + 4, r, f, k, c, v, t)
    }
    return runFrequentSlowly(s, pc, r, f, k, c, v, t)
}

// MARK: Iteration and patterns

/// The next element of an array that is iterated without an iterator, if it has one in its dense part
/// and the step it costs reaches no poll. Otherwise the general function decides.
@inline(__always)
private func arrayStep(_ registers: UnsafeMutablePointer<JSValue>, _ s: S) -> UnsafePointer<JSValue>? {
    let position = registers + 1
    let remaining = state(s).pointee.stepsRemaining
    guard position.isNumber, registers.isObject, remaining & 63 >= 1 else { return nil }
    let index = Int(truncatingIfNeeded: position.number.bitPattern)
    let element = registers.knownObject._withUnsafeGuaranteedRef { array -> UnsafePointer<JSValue>? in
        index < array.elements.count ? array.elements.storage(at: index) : nil
    }
    guard let element else { return nil }
    state(s).pointee.stepsRemaining = remaining &- 1
    position.words.pointee.payload = Double(bitPattern: UInt64(truncatingIfNeeded: index &+ 1))
    return element
}

@inline(__always)
private func runIteratorNext(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    guard let element = arrayStep(pc.register(2, r), s) else { return runSlowly(s, pc, r, f, k, c, v, t) }
    copy(element, to: pc.register(1, r), s, pc + 4, r, f, k, c, v, t)
}

@inline(__always)
private func runIteratorValue(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    guard let element = arrayStep(pc.register(2, r), s) else { return runSlowly(s, pc, r, f, k, c, v, t) }
    copy(element, to: pc.register(1, r), s, pc + 3, r, f, k, c, v, t)
}

@inline(__always)
private func runRequireObject(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    guard !pc.register(1, r).isNullish else { return runSlowly(s, pc, r, f, k, c, v, t) }
    next(s, pc + 3, r, f, k, c, v, t)
}

@inline(__always)
private func runEndFinally(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let completion = pc.register(1, r)
    guard completion.isNumber, completion.number != JSExceptionHandler.thrownCompletion else {
        return runSlowly(s, pc, r, f, k, c, v, t)
    }
    next(s, pc + 2, r, f, k, c, v, t)
}

@inline(__always)
private func runCheckThis(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    guard thisRegister(r).isObject else { return runSlowly(s, pc, r, f, k, c, v, t) }
    next(s, pc + 1, r, f, k, c, v, t)
}

/// A constructor without a record and of a class without fields only has to move the object.
@inline(__always)
private func runBindThis(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let source = pc.register(1, r)
    let this = thisRegister(r)
    guard frame(f).pointee.scopeDepth == 0, this.isPlain, source.isObject,
        (this - 1).knownObject._withUnsafeGuaranteedRef({ $0.hasNoClassElements })
    else { return runSlowly(s, pc, r, f, k, c, v, t) }
    this.words.pointee = source.words.pointee
    source.setUndefined()
    next(s, pc + 2, r, f, k, c, v, t)
}

@_transparent
private func thisRegister(_ registers: UnsafeMutableRawPointer) -> UnsafeMutablePointer<JSValue> {
    registers.assumingMemoryBound(to: JSValue.self) + JSBytecode.thisRegister
}

// MARK: Templates and constructors

@inline(never)
private func storeTemplateObject(
    _ target: UnsafeMutablePointer<JSValue>,
    _ cached: Unmanaged<JSObject>
) {
    if !target.isPlain { target.end() }
    target.initialize(to: .object(cached.takeUnretainedValue()))
}

/// Returns the cached frozen template array for a call site without going through `runSlowly`.
/// Reuses an existing identical object reference in the destination register with zero ARC.
@inline(__always)
private func runTemplateObject(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let cached = frame(f).pointee.code._withUnsafeGuaranteedRef { code -> Unmanaged<JSObject>? in
        code.templates[pc[2]].pointee.object.map(Unmanaged.passUnretained)
    }
    guard let cached else { return runSlowly(s, pc, r, f, k, c, v, t) }
    let target = pc.register(1, r)
    if !target.isObject || target.knownObject.toOpaque() != cached.toOpaque() {
        storeTemplateObject(target, cached)
    }
    next(s, pc + 3, r, f, k, c, v, t)
}

@inline(never)
private func appendSubstitutionFast(_ pc: PC, _ r: R, _ k: K) -> Bool {
    let result = pc.register(1, r)
    let sub = pc.register(2, r)
    let suffix = pc.constant(3, k)
    let subIsNumber = sub.isNumber
    guard result.words.pointee.tag == JSValueWords.stringTag,
        suffix.words.pointee.tag == JSValueWords.stringTag,
        subIsNumber || sub.words.pointee.tag == JSValueWords.stringTag
    else { return false }
    guard case .string(let text) = result.move() else {
        preconditionFailure("a template starts with a string")
    }
    result.setUndefined()
    let subText: JSString
    if subIsNumber {
        subText = JSNumber.text(from: sub.number)
    } else if case .string(let existing) = sub.pointee {
        subText = existing
    } else {
        preconditionFailure("substitution tag matched string")
    }
    guard case .string(let suffixText) = suffix.pointee else {
        preconditionFailure("the constant is a string")
    }
    let combined = text.appending(subText, suffixText)
    guard combined.byteCount <= JSInterpreter.maximumMaterializedBytes else {
        result.initialize(to: .string(text))
        return false
    }
    result.initialize(to: .string(combined))
    return true
}

/// Fast path for template-literal substitution concatenation when the substitution is a number or
/// string. Moves the destination string out to keep it uniquely referenced for in-place growth.
@inline(__always)
private func runAppendSubstitution(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    guard appendSubstitutionFast(pc, r, k) else {
        return runSlowly(s, pc, r, f, k, c, v, t)
    }
    next(s, pc + 4, r, f, k, c, v, t)
}

/// Fast path for `getSuperConstructor` inside a derived constructor body.
@inline(__always)
private func runGetSuperConstructor(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    guard frame(f).pointee.code._withUnsafeGuaranteedRef({ $0.entry.isDerived }) else {
        return runSlowly(s, pc, r, f, k, c, v, t)
    }
    let target = pc.register(1, r)
    let fn = (frame(f).pointee.registers + JSBytecode.functionRegister).knownObject
    guard let parent = fn._withUnsafeGuaranteedRef({ $0.prototypeRef }) else {
        if !target.isPlain { target.end() }
        target.setNull()
        return next(s, pc + 2, r, f, k, c, v, t)
    }
    if target.isObject, target.knownObject.toOpaque() == parent.toOpaque() {
        return next(s, pc + 2, r, f, k, c, v, t)
    }
    if !target.isPlain { target.end() }
    target.initialize(to: .object(parent.takeUnretainedValue()))
    next(s, pc + 2, r, f, k, c, v, t)
}

@inline(never)
private func constructFast(_ s: S, _ pc: PC, _ r: R, _ f: F, isSuper: Bool) -> JSFramePointer? {
    let window = pc.register(2, r)
    guard window.isObject, !isSuper || (window + 1).isObject else { return nil }
    let fnUnmanaged = window.knownObject
    let targetUnmanaged = isSuper ? (window + 1).knownObject : fnUnmanaged
    guard let codeUnmanaged = fnUnmanaged._withUnsafeGuaranteedRef({ $0.enteredCode }) else { return nil }
    let code = codeUnmanaged._withUnsafeGuaranteedRef { $0 }
    guard code.entry.isConstructor, code.isConstructedPlainly else { return nil }
    let state = state(s)
    let count = Int(pc[3])
    let registers = window - JSBytecode.functionRegister
    let registerCount = code.registerCount
    let end = registers + registerCount
    let depth = state.pointee.callDepth
    let remaining = state.pointee.stepsRemaining
    let steps = code.entrySteps &+ 2
    guard depth < state.pointee.maximumCallDepth, count <= registerCount, remaining & 63 >= steps,
        state.pointee.frameStack.holdsRegisters(upTo: end), let entered = state.pointee.frameStack.openFrame
    else { return nil }
    let top = state.pointee.frameStack.top
    let used = top < end ? top : end
    let parameterCount = code.parameterCount
    let isNewTarget = targetUnmanaged.toOpaque() == fnUnmanaged.toOpaque()
    var flags: JSFrame.Flags = isNewTarget ? .constructs.union(.isNewTarget) : .constructs
    if code.entry.isDerived {
        guard !code.entry.forwardsArguments else { return nil }
        flags = flags.union(.isDerived)
        // Only clear caller's stale registers after all bailout guards have passed.
        var clear = registers + (count < parameterCount ? count : parameterCount)
        while clear < used {
            if !clear.isPlain { clear.end() }
            clear.setUndefined()
            clear += 1
        }
        while clear < end {
            clear.setUndefined()
            clear += 1
        }
        if !(window + 1).isPlain { (window + 1).end() }
        (window + 1).setUndefined()
    } else {
        guard !code.entry.returnsObject else { return nil }
        let elementsUnmanaged = fnUnmanaged._withUnsafeGuaranteedRef { $0.classElements }
        if let elements = elementsUnmanaged {
            guard elements.privateMethods.isEmpty, elements.fields.count == 1,
                elements.fields[0].initializer == nil, !elements.fields[0].namesFunction
            else { return nil }
        }
        let protoUnmanaged = targetUnmanaged._withUnsafeGuaranteedRef { ctor -> Unmanaged<JSObject>? in
            guard let slot = ctor.ownDataSlot(packed: instanceOfPrototypePacked) else { return nil }
            let source = ctor.cachedStorage(at: slot)
            return source.isObject ? source.knownObject : nil
        }
        guard let protoUnmanaged else { return nil }
        let interpreter = state.pointee.interpreter.unsafelyUnwrapped
        let instance: JSObject? = interpreter._withUnsafeGuaranteedRef { vm in
            let realm = vm.realm
            let obj = protoUnmanaged._withUnsafeGuaranteedRef { proto in
                if let pooled = realm.takeOrdinaryObject(
                    prototype: proto,
                    shape: realm.shapes.root(.ordinary)
                ) {
                    realm.add(pooled)
                    return pooled
                }
                return vm.makeObject(prototype: proto)
            }
            obj.reserveSlots(targetUnmanaged._withUnsafeGuaranteedRef { $0.instanceSlots })
            if let elements = elementsUnmanaged {
                let added = elements.fields.withUnsafeMutableBufferPointer { fields in
                    obj.addConstantField(&fields.baseAddress.unsafelyUnwrapped.pointee, realm)
                }
                guard added else { return nil }
            }
            return obj
        }
        guard let instance else { return nil }
        // Only clear caller's stale registers after all bailout guards have passed.
        var clear = registers + (count < parameterCount ? count : parameterCount)
        while clear < used {
            if !clear.isPlain { clear.end() }
            clear.setUndefined()
            clear += 1
        }
        while clear < end {
            clear.setUndefined()
            clear += 1
        }
        if let ntReg = code.entry.newTargetRegister {
            (registers + ntReg).initialize(to: .object(targetUnmanaged.takeUnretainedValue()))
        }
        if !(window + 1).isPlain { (window + 1).end() }
        (window + 1).initialize(to: .object(instance))
        state.pointee.stepsRemaining = remaining &- steps
        frame(f).pointee.instruction = pc
        if top < end { state.pointee.frameStack.top = end }
        entered.start(
            codeUnmanaged,
            at: code.words,
            registers: registers,
            scope: fnUnmanaged._withUnsafeGuaranteedRef { $0.closureToEnter },
            flags: flags,
            callerIsStrict: state.pointee.strict,
            callerStep: 4,
            callerTop: top,
            result: pc.register(1, r),
            caller: frame(f),
            sourceDepth: state.pointee.sourceDepth
        )
        state.pointee.frameStack.enter(entered)
        state.pointee.callDepth = depth &+ 1
        state.pointee.strict = code.strict
        state.pointee.frame = entered
        return entered
    }
    if let ntReg = code.entry.newTargetRegister {
        (registers + ntReg).initialize(to: .object(targetUnmanaged.takeUnretainedValue()))
    }
    state.pointee.stepsRemaining = remaining &- steps
    frame(f).pointee.instruction = pc
    if top < end { state.pointee.frameStack.top = end }
    entered.start(
        codeUnmanaged,
        at: code.words,
        registers: registers,
        scope: fnUnmanaged._withUnsafeGuaranteedRef { $0.closureToEnter },
        flags: flags,
        callerIsStrict: state.pointee.strict,
        callerStep: 4,
        callerTop: top,
        result: pc.register(1, r),
        caller: frame(f),
        sourceDepth: state.pointee.sourceDepth
    )
    state.pointee.frameStack.enter(entered)
    state.pointee.callDepth = depth &+ 1
    state.pointee.strict = code.strict
    state.pointee.frame = entered
    return entered
}

/// Fast path for `new C(args)` and `super(args)` when the constructor is a script constructor with
/// plain frame entry. Handles ordinary constructors (with at most one constant instance field) and
/// non-forwarding derived constructors.
@inline(__always)
private func runConstruct(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let isSuper = UInt8(truncatingIfNeeded: pc.pointee) == JSOpcode.superCall.rawValue
    guard let entered = constructFast(s, pc, r, f, isSuper: isSuper) else {
        return runSlowly(s, pc, r, f, k, c, v, t)
    }
    let (registers, constants, readCaches, variables, first) = parts(of: entered)
    next(s, first, registers, UnsafeMutableRawPointer(entered), constants, readCaches, variables, t)
}

@inline(never)
private func finishLeavingConstructor(_ s: S, _ pc: PC, _ r: R, _ f: F) -> (JSFramePointer, Int)? {
    let frame = frame(f)
    let flags = frame.pointee.flags.rawValue
    let ret = pc.register(1, r)
    let registers = frame.pointee.registers
    let this = registers + JSBytecode.thisRegister
    guard ret.isPlain, (flags & JSFrame.Flags.isDerived.rawValue) == 0 || ret.isUndefined, this.isObject
    else { return nil }
    if (flags & JSFrame.Flags.isNewTarget.rawValue) != 0 {
        (registers + JSBytecode.functionRegister).knownObject._withUnsafeGuaranteedRef { constructor in
            let node = unsafeDowncast(constructor, to: JSFunction.self).nodeRef
            this.knownObject._withUnsafeGuaranteedRef { object in
                node?._withUnsafeGuaranteedRef { node in
                    if !object.matchesInstanceLayout(of: node) { node.noteInstance(object) }
                }
            }
        }
    }
    let result = frame.pointee.result
    let step = Int(frame.pointee.callerStep)
    let end = registers + frame.pointee.code._withUnsafeGuaranteedRef { $0.registerCount }
    // Save `this` and clear its slot before ending the window: for `super()`, `result` IS
    // `registers + JSBytecode.functionRegister`, so writing `result` before ending would drop it.
    let objectWord = this.words.pointee
    this.setUndefined()
    var register = registers + JSBytecode.functionRegister
    while register < end {
        if !register.isPlain { register.end() }
        register += 1
    }
    if !result.isPlain { result.end() }
    result.words.pointee = objectWord
    let state = state(s)
    let caller = frame.pointee.caller
    state.pointee.frameStack.top = frame.pointee.callerTop.unsafelyUnwrapped
    state.pointee.callDepth = state.pointee.callDepth &- 1
    state.pointee.strict = frame.pointee.callerIsStrict
    state.pointee.frame = caller
    state.pointee.frameStack.leave(frame)
    guard let caller else { return nil }
    return (caller, step)
}

/// Fast path for returning from a plain constructor (non-entry, non-proxy) with a primitive return value.
@inline(never)
private func runLeavingConstructor(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    guard let (caller, step) = finishLeavingConstructor(s, pc, r, f) else {
        return runSlowly(s, pc, r, f, k, c, v, t)
    }
    resume(s, caller.pointee.instruction.unsafelyUnwrapped + step, caller)
}

// MARK: Calls

/// Enters the function in the window of a call, if that takes nothing but a frame and registers that
/// are at hand. The receiver of a method is in place, and any other call has none.
@inline(__always)
private func enter(
    isMethod: Bool,
    callerStep: UInt8 = 4,
    _ s: S,
    _ pc: PC,
    _ r: R,
    _ f: F,
    _ k: K,
    _ c: C,
    _ v: V,
    _ t: T
) {
    let window = pc.register(2, r)
    guard window.isObject, let code = window.knownObject._withUnsafeGuaranteedRef({ $0.codeToEnter })
    else { return runCallSlowly(s, pc, r, f, k, c, v, t) }
    if isMethod {
        guard code.isCalledPlainly || code.isCalledPlainlyOnObjects && (window + 1).isObject else {
            return runCallSlowly(s, pc, r, f, k, c, v, t)
        }
    } else {
        guard code.isCalledPlainly else { return runCallSlowly(s, pc, r, f, k, c, v, t) }
    }
    // The register for the receiver can hold a value that has to end first, which takes a call. The
    // one for the value of the call keeps what it holds until the function returns: it can be the
    // register of a name, which still has its old value if the function throws.
    let result = pc.register(1, r)
    guard isMethod || (window + 1).isPlain else { return runClearingWindow(s, pc, r, f, k, c, v, t) }
    let state = state(s)
    let count = Int(pc[3])
    let registers = window - JSBytecode.functionRegister
    let registerCount = code.registerCount
    let end = registers + registerCount
    let depth = state.pointee.callDepth
    let remaining = state.pointee.stepsRemaining
    let steps = code.entrySteps &+ 2
    // A function with fewer registers than arguments has to end those behind its registers, and a
    // charge that reaches a poll can throw.
    guard depth < state.pointee.maximumCallDepth, count <= registerCount, remaining & 63 >= steps,
        state.pointee.frameStack.holdsRegisters(upTo: end), let entered = state.pointee.frameStack.openFrame
    else { return runCallSlowly(s, pc, r, f, k, c, v, t) }
    // The registers behind the parameters start as `undefined`. Those that the caller has used before
    // can hold a value that has to end first. The registers above have no value.
    let top = state.pointee.frameStack.top
    let used = top < end ? top : end
    let parameterCount = code.parameterCount
    var register = registers + (count < parameterCount ? count : parameterCount)
    while register < used {
        guard register.isPlain else { return runClearingWindow(s, pc, r, f, k, c, v, t) }
        register.setUndefined()
        register += 1
    }
    while register < end {
        register.setUndefined()
        register += 1
    }
    // Nothing can fail from here on.
    state.pointee.stepsRemaining = remaining &- steps
    frame(f).pointee.instruction = pc
    if !isMethod { (window + 1).setUndefined() }
    if top < end { state.pointee.frameStack.top = end }
    // The window keeps the function, which keeps the closure and the code.
    entered.start(
        code,
        at: code.words,
        registers: registers,
        scope: window.knownObject._withUnsafeGuaranteedRef { $0.closureToEnter },
        flags: .none,
        callerIsStrict: state.pointee.strict,
        callerStep: callerStep,
        callerTop: top,
        result: result,
        caller: frame(f),
        sourceDepth: state.pointee.sourceDepth
    )
    state.pointee.frameStack.enter(entered)
    state.pointee.callDepth = depth &+ 1
    state.pointee.strict = code.strict
    state.pointee.frame = entered
    let (constants, readCaches, variables, first) = code.tables
    #if arch(arm64) && os(macOS)
        let jitThreshold = state.pointee.jitThreshold
        if jitThreshold != .max {
            if code.jitTier2Entry != nil {
                return runJITBridge(
                    s,
                    first,
                    UnsafeMutableRawPointer(registers),
                    UnsafeMutableRawPointer(entered),
                    constants,
                    readCaches,
                    variables,
                    t
                )
            }
            if code.jitEntry != nil {
                if !code.jitIsSmallLeaf || jitThreshold == 1 || frame(f).pointee.code.jitEntry != nil {
                    return runJITBridge(
                        s,
                        first,
                        UnsafeMutableRawPointer(registers),
                        UnsafeMutableRawPointer(entered),
                        constants,
                        readCaches,
                        variables,
                        t
                    )
                }
            } else {
                let effectiveThreshold = JSInterpreter.baselineThreshold(
                    base: jitThreshold,
                    wordCount: code.wordCount
                )
                if code.callCount < effectiveThreshold, code.bumpCallCount() >= effectiveThreshold {
                    return runJITBridge(
                        s,
                        first,
                        UnsafeMutableRawPointer(registers),
                        UnsafeMutableRawPointer(entered),
                        constants,
                        readCaches,
                        variables,
                        t
                    )
                }
            }
        }
    #endif
    next(
        s,
        first,
        UnsafeMutableRawPointer(registers),
        UnsafeMutableRawPointer(entered),
        constants,
        readCaches,
        variables,
        t
    )
}

@inline(__always)
private func runCall(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    enter(isMethod: false, s, pc, r, f, k, c, v, t)
}

@inline(__always)
private func runCallMethod(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    enter(isMethod: true, s, pc, r, f, k, c, v, t)
}

/// Fused named property load + method call. Reuses the function register without reference-counting when the
/// same method is called repeatedly in a loop, and handles polymorphic 2nd–4th shapes via `runCallNamedOther`.
@inline(__always)
private func runCallNamed(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let window = pc.register(2, r)
    let object = window + 1
    guard object.isObject else { return runCallNamedSlowly(s, pc, r, f, k, c, v, t) }
    let cache = pc.readCache(5, c)
    let source: UnsafeMutablePointer<JSValue>
    if object.shapeID == cache.pointee.ownShape {
        source = object.cachedStorage(at: cache.pointee.ownSlot)
    } else if let inherited = JSReadCache.inheritedData(cache, of: object.knownObject) {
        source = inherited
    } else if cache.pointee.hasMore {
        return runCallNamedOther(s, pc, r, f, k, c, v, t)
    } else {
        return runCallNamedSlowly(s, pc, r, f, k, c, v, t)
    }
    guard source.isObject else { return runCallNamedSlowly(s, pc, r, f, k, c, v, t) }
    guard window.isObject,
        window.words.pointee.payload.bitPattern == source.words.pointee.payload.bitPattern
    else { return runCallNamedOther(s, pc, r, f, k, c, v, t) }
    return enter(
        isMethod: true,
        callerStep: UInt8(JSBytecode.callNamedLength),
        s,
        pc,
        r,
        f,
        k,
        c,
        v,
        t
    )
}

/// Handles polymorphic 2nd–4th shapes and function-register updates for `callNamed`.
@inline(never)
private func runCallNamedOther(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let window = pc.register(2, r)
    let object = window + 1
    let cache = pc.readCache(5, c)
    guard let source = JSReadCache.findData(cache, of: object.knownObject), source.isObject else {
        return runCallNamedSlowly(s, pc, r, f, k, c, v, t)
    }
    if !window.isObject || window.words.pointee.payload.bitPattern != source.words.pointee.payload.bitPattern
    {
        _ = source.knownObject.retain()
        if window.isObject {
            let old = window.knownObject
            window.words.pointee = source.words.pointee
            old.release()
        } else {
            if !window.isPlain { window.clear() }
            window.words.pointee = source.words.pointee
        }
    }
    return enter(
        isMethod: true,
        callerStep: UInt8(JSBytecode.callNamedLength),
        s,
        pc,
        r,
        f,
        k,
        c,
        v,
        t
    )
}

/// Ends the values that a call found in the registers that the function starts with, and carries out
/// the call again.
@inline(never)
private func runClearingWindow(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    frame(f).pointee.instruction = pc
    let window = pc.register(2, r)
    let opcode = UInt8(truncatingIfNeeded: pc.pointee)
    let isMethod = opcode == JSOpcode.callMethod.rawValue || opcode == JSOpcode.callNamed.rawValue
    if !isMethod { (window + 1).end() }
    if window.isObject, let code = window.knownObject._withUnsafeGuaranteedRef({ $0.codeToEnter }) {
        let count = Int(pc[3])
        let registers = window - JSBytecode.functionRegister
        let top = state(s).pointee.frameStack.top
        let end = registers + code.registerCount
        let parameterCount = code.parameterCount
        var register = registers + (count < parameterCount ? count : parameterCount)
        while register < end, register < top {
            register.end()
            register += 1
        }
    }
    if opcode == JSOpcode.callNamed.rawValue {
        runCallNamed(s, pc, r, f, k, c, v, t)
    } else if isMethod {
        runCallMethod(s, pc, r, f, k, c, v, t)
    } else {
        runCall(s, pc, r, f, k, c, v, t)
    }
}

// MARK: Completion

/// Ends a function without environment records and moves the value of its operand to the register that
/// the call named. The function goes on in its caller, or ends the instructions if other code has
/// started it.
///
/// The function and the receiver of a call from an instruction stay in the window, which is a part of
/// the caller's registers. A loop that calls the same function again then finds both in place and
/// counts no reference.
@inline(__always)
private func runReturn(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let frame = frame(f)
    guard frame.pointee.scopeDepth == 0, frame.pointee.flags.rawValue == 0 else {
        return runLeaving(s, pc, r, f, k, c, v, t)
    }
    let source = pc.register(1, r)
    let result = frame.pointee.result
    var register = frame.pointee.registers
    let end = register + frame.pointee.code._withUnsafeGuaranteedRef { $0.registerCount }
    // A value that has to end takes a call.
    guard result.isPlain else { return runLeaving(s, pc, r, f, k, c, v, t) }
    while register < end {
        if !register.isPlain, register != source { return runLeaving(s, pc, r, f, k, c, v, t) }
        register += 1
    }
    // The value moves as plain memory. Its register lies below those of this function.
    result.words.pointee = source.words.pointee
    source.setUndefined()
    let state = state(s)
    let caller = frame.pointee.caller.unsafelyUnwrapped
    let step = Int(frame.pointee.callerStep)
    state.pointee.frameStack.top = frame.pointee.callerTop.unsafelyUnwrapped
    state.pointee.callDepth = state.pointee.callDepth &- 1
    state.pointee.strict = frame.pointee.callerIsStrict
    state.pointee.frame = caller
    state.pointee.frameStack.leave(frame)
    let (registers, constants, readCaches, variables, call) = parts(of: caller)
    next(
        s,
        call + step,
        registers,
        UnsafeMutableRawPointer(caller),
        constants,
        readCaches,
        variables,
        t
    )
}

/// The same for a function whose registers hold values that have to end, for a getter frame, and for one that
/// other code has started. Every other function ends in the general way.
@inline(never)
private func runLeaving(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let frame = frame(f)
    let flags = frame.pointee.flags.rawValue
    guard frame.pointee.scopeDepth == 0 else {
        return runSlowly(s, pc, r, f, k, c, v, t)
    }
    if flags >= JSFrame.Flags.isProxyGet.rawValue {
        return runLeavingProxy(s, pc, r, f, k, c, v, t)
    }
    if (flags & JSFrame.Flags.constructs.rawValue) != 0, (flags & JSFrame.Flags.isEntry.rawValue) == 0 {
        return runLeavingConstructor(s, pc, r, f, k, c, v, t)
    }
    guard
        flags <= JSFrame.Flags.isEntry.rawValue || flags == JSFrame.Flags.isGetter.rawValue
            || flags == JSFrame.Flags.isSetter.rawValue
    else {
        return runSlowly(s, pc, r, f, k, c, v, t)
    }
    let result = frame.pointee.result
    var register = frame.pointee.registers
    // The register for the value can hold the last reference to this function, and with it to the code.
    let end = register + frame.pointee.code._withUnsafeGuaranteedRef { $0.registerCount }
    let step = Int(frame.pointee.callerStep)
    if flags == JSFrame.Flags.isSetter.rawValue {
        pc.register(1, r).end()
        (register + JSBytecode.functionRegister).end()
        (register + JSBytecode.thisRegister).end()
    } else {
        result.end()
        result.words.pointee = pc.register(1, r).words.pointee
        pc.register(1, r).setUndefined()
        // A getter owns its whole window above the caller's registers; code that started `execute` owns `this`.
        if flags == JSFrame.Flags.isGetter.rawValue {
            (register + JSBytecode.functionRegister).end()
            (register + JSBytecode.thisRegister).end()
        } else if flags != 0 {
            (register + JSBytecode.thisRegister).end()
        }
    }
    while register < end {
        if !register.isPlain { register.end() }
        register += 1
    }
    let state = state(s)
    let caller = frame.pointee.caller
    state.pointee.frameStack.top = frame.pointee.callerTop.unsafelyUnwrapped
    state.pointee.callDepth = state.pointee.callDepth &- 1
    state.pointee.strict = frame.pointee.callerIsStrict
    state.pointee.frame = caller
    state.pointee.frameStack.leave(frame)
    guard flags != JSFrame.Flags.isEntry.rawValue, let caller else { return }
    resume(s, caller.pointee.instruction.unsafelyUnwrapped + step, caller)
}

@inline(never)
private func runLeavingProxy(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    let frame = frame(f)
    let flags = frame.pointee.flags.rawValue
    let saved = frame.pointee.callerTop.unsafelyUnwrapped
    let ret = pc.register(1, r)
    if flags == JSFrame.Flags.isProxyGet.rawValue {
        guard
            saved.knownObject._withUnsafeGuaranteedRef({
                $0.storesEveryNamedProperty && $0.shape.flags.contains(.allPlain)
            })
        else {
            return runSlowly(s, pc, r, f, k, c, v, t)
        }
        let result = frame.pointee.result
        if !result.words.pointee.isReferenceFree { result.end() }
        result.words.pointee = ret.words.pointee
        ret.setUndefined()
    } else if flags == JSFrame.Flags.isProxySet.rawValue {
        guard let ok = ret.plainTruth else {
            return runSlowly(s, pc, r, f, k, c, v, t)
        }
        if ok {
            guard
                saved.knownObject._withUnsafeGuaranteedRef({
                    $0.storesEveryNamedProperty && $0.shape.flags.contains(.allPlain)
                })
            else {
                return runSlowly(s, pc, r, f, k, c, v, t)
            }
        } else if frame.pointee.callerIsStrict {
            return runSlowly(s, pc, r, f, k, c, v, t)
        }
    } else if flags == JSFrame.Flags.isProxyHas.rawValue {
        guard let ok = ret.plainTruth else {
            return runSlowly(s, pc, r, f, k, c, v, t)
        }
        if !ok {
            guard
                saved.knownObject._withUnsafeGuaranteedRef({
                    $0.storesEveryNamedProperty && $0.extensible && $0.shape.flags.contains(.allPlain)
                })
            else {
                return runSlowly(s, pc, r, f, k, c, v, t)
            }
        }
        let result = frame.pointee.result
        if !result.words.pointee.isReferenceFree { result.end() }
        result.setBoolean(ok)
    } else {
        return runSlowly(s, pc, r, f, k, c, v, t)
    }
    var register = saved
    let end = frame.pointee.registers + frame.pointee.code._withUnsafeGuaranteedRef { $0.registerCount }
    while register < end {
        if register.isObject {
            register.knownObject.release()
        } else if !register.words.pointee.isReferenceFree {
            register.clear()
        }
        register += 1
    }
    let state = state(s)
    let caller = frame.pointee.caller.unsafelyUnwrapped
    let step = Int(frame.pointee.callerStep)
    state.pointee.frameStack.top = saved
    state.pointee.callDepth = state.pointee.callDepth &- 1
    state.pointee.strict = frame.pointee.callerIsStrict
    state.pointee.frame = caller
    state.pointee.frameStack.leave(frame)
    let (registers, constants, readCaches, variables, call) = parts(of: caller)
    next(
        s,
        call + step,
        registers,
        UnsafeMutableRawPointer(caller),
        constants,
        readCaches,
        variables,
        t
    )
}

// MARK: The table

/// The function for each instruction, by the byte of its opcode. Every other byte has one that stops.
/// The functions have the calling convention of C, which is the one that the compiler lets a table hold.
/// Those for the common case are inlined into the function that the compiler makes for that convention,
/// which would otherwise start with a jump to them. The ones that convert a number to an integer keep
/// the jump: the compiler does not inline the instruction for that conversion there and calls it.
nonisolated(unsafe) let jsHandlers: UnsafePointer<JSHandler> = {
    let table = UnsafeMutablePointer<JSHandler>.allocate(capacity: 256)
    table.initialize(repeating: runInvalid, count: 256)
    for opcode in JSOpcode.allCases { table[Int(opcode.rawValue)] = handler(of: opcode) }
    return UnsafePointer(table)
}()

@inline(__always)
private func runInvalid(_ s: S, _ pc: PC, _ r: R, _ f: F, _ k: K, _ c: C, _ v: V, _ t: T) {
    preconditionFailure("word \(pc.pointee) is no instruction")
}

@_transparent
private func state(_ pointer: UnsafeMutableRawPointer) -> UnsafeMutablePointer<JSInterpreter.ExecutionState> {
    pointer.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
}

@_transparent
private func frame(_ pointer: UnsafeMutableRawPointer) -> JSFramePointer {
    pointer.assumingMemoryBound(to: JSFrame.self)
}

private func handler(of opcode: JSOpcode) -> JSHandler {
    switch opcode {
    case .loadConstant: runLoadConstant
    case .loadUndefined: runLoadUndefined
    case .loadNull: runLoadNull
    case .loadTrue: runLoadTrue
    case .loadFalse: runLoadFalse
    case .move: runMove
    case .negate: runNegate
    case .bitwiseNot: runBitwiseNot
    case .not: runNot
    case .increment: runIncrement
    case .decrement: runDecrement
    case .postIncrement: runPostIncrement
    case .postDecrement: runPostDecrement
    case .less: runLess
    case .greater: runGreater
    case .lessOrEqual: runLessOrEqual
    case .greaterOrEqual: runGreaterOrEqual
    case .strictlyEqual: runStrictlyEqual
    case .strictlyNotEqual: runStrictlyNotEqual
    case .jump: runJump
    case .jumpIfTrue: runJumpIfTrue
    case .jumpIfFalse: runJumpIfFalse
    case .jumpIfNullish: runJumpIfNullish
    case .jumpIfNotNullish: runJumpIfNotNullish
    case .loop: runLoop
    case .getVariable: runGetVariable
    case .getCallVariable: runGetCallVariable
    case .instanceOf: runInstanceOf
    case .isIn: runIsIn
    case .setVariable: runSetVariable
    case .resolveVariable: runResolveVariable
    case .resolveAndGetVariable: runResolveAndGetVariable
    case .setResolvedVariable: runSetResolvedVariable
    case .initializeVariable: runInitializeVariable
    case .incrementVariable: runIncrementVariable
    case .postIncrementVariable: runPostIncrementVariable
    case .getNamed: runGetNamed
    case .getLength: runGetLength
    case .setNamed: runSetNamed
    case .getPrivate: runGetPrivate
    case .setPrivate: runSetPrivate
    case .hasPrivate: runHasPrivate
    case .getElement: runGetElement
    case .setElement: runSetElement
    case .call: runCall
    case .callMethod: runCallMethod
    case .callNamed: runCallNamed
    case .return: runReturn
    case .add: runAdd
    case .addNumber: runAddNumber
    case .subtract: runSubtract
    case .subtractNumber: runSubtractNumber
    case .multiply: runMultiply
    case .multiplyNumber: runMultiplyNumber
    case .divide: runDivide
    case .divideNumber: runDivideNumber
    case .bitwiseAnd: runBitwiseAnd
    case .bitwiseAndNumber: runBitwiseAndNumber
    case .bitwiseOr: runBitwiseOr
    case .bitwiseOrNumber: runBitwiseOrNumber
    case .bitwiseXor: runBitwiseXor
    case .bitwiseXorNumber: runBitwiseXorNumber
    case .leftShift: runLeftShift
    case .leftShiftNumber: runLeftShiftNumber
    case .rightShift: runRightShift
    case .rightShiftNumber: runRightShiftNumber
    case .unsignedRightShift: runUnsignedRightShift
    case .remainder: runRemainder
    case .remainderNumber: runRemainderNumber
    case .jumpIfLess: runJumpIfLess
    case .jumpIfNotLess: runJumpIfNotLess
    case .jumpIfLessNumber: runJumpIfLessNumber
    case .jumpIfNotLessNumber: runJumpIfNotLessNumber
    case .jumpIfGreater: runJumpIfGreater
    case .jumpIfNotGreater: runJumpIfNotGreater
    case .jumpIfGreaterNumber: runJumpIfGreaterNumber
    case .jumpIfNotGreaterNumber: runJumpIfNotGreaterNumber
    case .jumpIfLessOrEqual: runJumpIfLessOrEqual
    case .jumpIfNotLessOrEqual: runJumpIfNotLessOrEqual
    case .jumpIfGreaterOrEqual: runJumpIfGreaterOrEqual
    case .jumpIfStrictlyEqual: runJumpIfStrictlyEqual
    case .jumpIfStrictlyNotEqual: runJumpIfStrictlyNotEqual
    case .unsignedRightShiftNumber: runUnsignedRightShiftNumber
    case .jumpIfLessOrEqualNumber: runJumpIfLessOrEqualNumber
    case .jumpIfNotLessOrEqualNumber: runJumpIfNotLessOrEqualNumber
    case .jumpIfNotGreaterOrEqual: runJumpIfNotGreaterOrEqual
    case .jumpIfGreaterOrEqualNumber: runJumpIfGreaterOrEqualNumber
    case .jumpIfNotGreaterOrEqualNumber: runJumpIfNotGreaterOrEqualNumber
    case .jumpIfStrictlyEqualNumber: runJumpIfStrictlyEqualNumber
    case .jumpIfStrictlyNotEqualNumber: runJumpIfStrictlyNotEqualNumber
    case .toNumber, .toNumeric: runToNumber
    case .jumpIfNotUndefined: runJumpIfNotUndefined
    case .switchInteger, .switchNumber: runSwitch
    case .iteratorNext: runIteratorNext
    case .iteratorValue: runIteratorValue
    case .requireObject: runRequireObject
    case .endFinally: runEndFinally
    case .checkThis: runCheckThis
    case .bindThis: runBindThis
    case .getSuperConstructor: runGetSuperConstructor
    case .templateObject: runTemplateObject
    case .appendSubstitution: runAppendSubstitution
    case .construct, .superCall: runConstruct
    case .newObject, .newArray, .newObjectFromPlan, .newFunction, .appendSpread, .pushScope, .popScope,
        .copyScope:
        runFastLiteralOrScope
    case .throwUninitialized, .throwConstantAssignment, .throwReferenceError, .power,
        .typeOf, .looselyEqual,
        .looselyNotEqual, .typeOfVariable, .decrementVariable, .postDecrementVariable, .hoistFunction,
        .hoistGlobalFunction,
        .deleteVariable, .getOuterThis, .getOuterNewTarget, .importMeta, .pushWith,
        .beginClass, .classKey, .finishClass, .setStrict, .getSuperBase,
        .getSuperNamed, .getSuper, .setSuper, .deleteMember,
        .toPropertyKey, .appendElements, .appendHoles,
        .defineProperty, .defineComputedProperty, .newRegExp,
        .dynamicImport, .callWithSpread, .applyElements,
        .applyElementsTo,
        .constructWithSpread, .superCallWithSpread, .bindOuterThis,
        .matchPattern, .throw, .getIterator, .iteratorRest,
        .iteratorClose, .forInStart, .forInNext, .restObject, .getDisposer, .dispose, .createGenerator,
        .yield,
        .yieldStar, .returnGenerator, .await, .returnAsync, .getAsyncIterator, .asyncNext, .iteratorResult,
        .asyncClose, .checkClosed, .yieldAsync, .delegate, .returnAsyncGenerator, .getAsyncDisposer,
        .disposeNext,
        .disposalFailed:
        runSlowly
    }
}

/// The operands of an instruction, by their position in it. The opcode has position 0.
extension UnsafePointer<Int32> {
    @_transparent
    func register(_ index: Int, _ registers: UnsafeMutableRawPointer) -> UnsafeMutablePointer<JSValue> {
        (registers + Int(self[index])).assumingMemoryBound(to: JSValue.self)
    }

    @_transparent
    func constant(_ index: Int, _ constants: UnsafeRawPointer) -> UnsafePointer<JSValue> {
        (constants + Int(self[index])).assumingMemoryBound(to: JSValue.self)
    }

    @_transparent
    func readCache(_ index: Int, _ caches: UnsafeMutableRawPointer) -> UnsafeMutablePointer<JSReadCache> {
        (caches + Int(self[index])).assumingMemoryBound(to: JSReadCache.self)
    }

    @_transparent
    func writeCache(_ index: Int, _ caches: UnsafeMutableRawPointer) -> UnsafeMutablePointer<JSWriteCache> {
        (caches + Int(self[index])).assumingMemoryBound(to: JSWriteCache.self)
    }

    /// The cache of a variable, which is the first field of its site.
    @_transparent
    fileprivate func environmentCache(_ index: Int, _ variables: UnsafeMutableRawPointer)
        -> UnsafeMutablePointer<JSEnvironmentCache>
    {
        (variables + Int(self[index])).assumingMemoryBound(to: JSEnvironmentCache.self)
    }
}

extension UnsafeMutablePointer<JSEnvironmentCache> {
    /// The binding in a record with fixed slots, which can still lack a value, or nil if the function for
    /// the other cases has to find it.
    @_transparent
    fileprivate func fixedBinding(from frame: JSFramePointer) -> UnsafeMutablePointer<JSScope.Binding>? {
        guard let start = pointee.fixedStart else { return nil }
        return JSScope.fixedBinding(
            from: frame.pointee.scope,
            startLayout: start,
            distance: Int(pointee.distance),
            targetLayout: pointee.targetLayout.unsafelyUnwrapped,
            slot: Int(pointee.slot)
        )
    }
}

extension UnsafeMutablePointer<JSEnvironmentCache> {
    /// Where the global object has the value of the name, if the lookup from the record of `frame` has
    /// ended there before and nothing has changed since. Nil if the function for the other cases has to
    /// find it.
    @_transparent
    fileprivate func globalStorage(
        from frame: JSFramePointer,
        _ state: UnsafeMutablePointer<JSInterpreter.ExecutionState>
    ) -> UnsafePointer<JSValue>? {
        guard let place = globalPlace(from: frame.pointee.scope, epoch: state.pointee.bindingEpoch) else {
            return nil
        }
        return state.pointee.globalObject.unsafelyUnwrapped._withUnsafeGuaranteedRef { object in
            object.shapeID == place.shape ? UnsafePointer(object.cachedStorage(at: place.slot)) : nil
        }
    }

    /// Where the global object has the value of the name as writable data, under the same conditions.
    @_transparent
    fileprivate func globalWriteStorage(
        from frame: JSFramePointer,
        _ state: UnsafeMutablePointer<JSInterpreter.ExecutionState>
    ) -> UnsafeMutablePointer<JSValue>? {
        guard let place = globalWritePlace(from: frame.pointee.scope, epoch: state.pointee.bindingEpoch)
        else { return nil }
        return state.pointee.globalObject.unsafelyUnwrapped._withUnsafeGuaranteedRef { object in
            object.shapeID == place.shape ? object.cachedStorage(at: place.slot) : nil
        }
    }
}

extension UnsafeMutablePointer<JSScope.Binding> {
    // A binding in a fixed slot is never an import.

    @_transparent
    fileprivate var isReadable: Bool {
        pointee.flags.rawValue & JSScope.Binding.Flags.initialized.rawValue != 0
    }

    @_transparent
    fileprivate var isWritable: Bool { pointee.flags.rawValue & 3 == 3 }

    @_transparent
    fileprivate func initialize() {
        pointee.flags = JSScope.Binding.Flags(rawValue: pointee.flags.rawValue | 1)
    }
}

extension UnsafePointer<JSValue> {
    @_transparent
    var words: UnsafePointer<JSValueWords> {
        UnsafeRawPointer(self).assumingMemoryBound(to: JSValueWords.self)
    }

    /// If this is false, the function for the other cases still has to look at the value.
    @_transparent
    var isNumber: Bool { words.pointee.tag == JSValueWords.numberTag }

    /// The value, which is known to be a number.
    @_transparent
    var number: Double { words.pointee.payload }

    @_transparent
    var isNumberOrBoolean: Bool { words.pointee.tag < JSValueWords.otherTags }

    /// Whether the value holds no reference, so that it can be overwritten without releasing it and
    /// copied part by part.
    @_transparent
    var isPlain: Bool { words.pointee.isPlain }

    /// If this is false, the function for the other cases still has to look at the value.
    @_transparent
    var isObject: Bool { words.pointee.tag == JSValueWords.objectTag }

    /// The value, which is known to be an object, without a reference of its own.
    @_transparent
    var knownObject: Unmanaged<JSObject> {
        // The payload of an object is its address.
        let address = UnsafeRawPointer(self).assumingMemoryBound(to: UnsafeRawPointer.self).pointee
        return .fromOpaque(address)
    }
}

extension UnsafeMutablePointer<JSValue> {
    @_transparent
    var words: UnsafeMutablePointer<JSValueWords> {
        UnsafeMutableRawPointer(self).assumingMemoryBound(to: JSValueWords.self)
    }

    @_transparent
    var isNumber: Bool { UnsafePointer(self).isNumber }

    @_transparent
    var number: Double { UnsafePointer(self).number }

    @_transparent
    var isNumberOrBoolean: Bool { UnsafePointer(self).isNumberOrBoolean }

    @_transparent
    var isPlain: Bool { UnsafePointer(self).isPlain }

    @_transparent
    var isNullish: Bool { isPlain && !isNumberOrBoolean }

    @_transparent
    var isBoolean: Bool { words.pointee.tag == JSValueWords.booleanTag }

    /// `null` has the same tag and a payload of 1.
    @_transparent
    var isUndefined: Bool {
        words.pointee.tag == JSValueWords.undefinedTag
            && UnsafeMutableRawPointer(self).assumingMemoryBound(to: UInt8.self).pointee == 0
    }

    /// Whether a plain value counts as true, or nil for a value that is not plain.
    @_transparent
    var plainTruth: Bool? {
        let tag = words.pointee.tag
        if tag == JSValueWords.numberTag { return number != 0 && number == number }
        if tag == JSValueWords.booleanTag {
            return UnsafeMutableRawPointer(self).assumingMemoryBound(to: UInt8.self).pointee != 0
        }
        return isPlain ? false : nil
    }

    // The functions that follow store over a plain value, or in memory without a value.

    @_transparent
    func setNumber(_ number: Double) {
        words.pointee.payload = number
        words.pointee.tag = JSValueWords.numberTag
    }

    @_transparent
    func setBoolean(_ value: Bool) {
        words.pointee.payload = Double(bitPattern: value ? 1 : 0)
        words.pointee.tag = JSValueWords.booleanTag
    }

    @_transparent
    func setUndefined() {
        words.pointee.payload = 0
        words.pointee.upper = 0
        words.pointee.high = 0
        words.pointee.tag = JSValueWords.undefinedTag
    }

    @_transparent
    func setNull() {
        words.pointee.payload = Double(bitPattern: 1)
        words.pointee.upper = 0
        words.pointee.high = 0
        words.pointee.tag = JSValueWords.undefinedTag
    }

    // MARK: Objects

    /// If this is false, the function for the other cases still has to look at the value.
    @_transparent
    var isObject: Bool { UnsafePointer(self).isObject }

    /// The value, which is known to be an object, without a reference of its own.
    @_transparent
    var knownObject: Unmanaged<JSObject> { UnsafePointer(self).knownObject }

    // What follows is for values that are known to be objects.

    @_transparent
    var shapeID: UInt32 { knownObject._withUnsafeGuaranteedRef { $0.shapeID } }

    @_transparent
    func cachedStorage(at slot: UInt32) -> UnsafeMutablePointer<JSValue> {
        knownObject._withUnsafeGuaranteedRef { $0.cachedStorage(at: slot) }
    }

    /// Nil if the object is no array.
    @_transparent
    var arrayLength: Int? {
        knownObject._withUnsafeGuaranteedRef { $0.kind == .array ? $0.arrayLength : nil }
    }

    /// The storage of an element of a dense array, or nil.
    @inline(__always)
    func arrayElement(at number: Double) -> UnsafePointer<JSValue>? {
        knownObject._withUnsafeGuaranteedRef { object in
            let index = Int(JSNumber.toInt32(number))
            guard object.kind == .array, Double(index) == number, index >= 0, index < object.elements.count
            else { return nil }
            return object.elements.storage(at: index)
        }
    }

    /// The storage of an own data element of an unmapped `arguments` object, or nil.
    @inline(__always)
    func argumentsElement(at number: Double) -> UnsafePointer<JSValue>? {
        knownObject._withUnsafeGuaranteedRef { object in
            guard object.kind == .arguments, object.extra == nil, !object.isProxy else { return nil }
            let index = Int(JSNumber.toInt32(number))
            guard Double(index) == number, index >= 0,
                let packed = PackedASCII.integer(index),
                let propertyIndex = object.shape.index(packed: packed)
            else { return nil }
            let property = object.shape.property(at: propertyIndex)
            guard property.attributes.isData else { return nil }
            return UnsafePointer(object.cachedStorage(at: property.slot))
        }
    }

    /// Replaces an element of a dense array. Returns false if there is no such element.
    @inline(never)
    func storeArrayElement(at number: Double, _ value: UnsafePointer<JSValue>) -> Bool {
        knownObject._withUnsafeGuaranteedRef { object in
            let index = Int(JSNumber.toInt32(number))
            guard object.kind == .array, Double(index) == number, index >= 0 else { return false }
            return object.replaceElement(at: index, with: value.pointee)
        }
    }

    /// Moves the value out and leaves `undefined` in the register.
    @inline(__always)
    func take() -> JSValue {
        let value = move()
        initialize(to: .undefined)
        return value
    }

    /// Releases a value that is not plain.
    @inline(never)
    func clear() { _ = take() }

    /// Ends a value and leaves `undefined`.
    @inline(__always)
    func end() {
        if isObject {
            let object = knownObject
            setUndefined()
            releaseOrRecycle(object)
        } else if !words.pointee.isReferenceFree {
            clear()
        } else {
            setUndefined()
        }
    }
}

/// The parts of a `JSBytecode` that entering its function reads. Each is read through `Unmanaged`, which
/// counts no reference.
extension Unmanaged<JSBytecode> {
    @_transparent
    fileprivate var isCalledPlainly: Bool { _withUnsafeGuaranteedRef { $0.isCalledPlainly } }

    @_transparent
    fileprivate var isCalledPlainlyOnObjects: Bool {
        _withUnsafeGuaranteedRef { $0.isCalledPlainlyOnObjects }
    }

    @_transparent
    fileprivate var isPlainGetter: Bool {
        _withUnsafeGuaranteedRef { $0.isPlainGetter }
    }

    @_transparent
    fileprivate var registerCount: Int { _withUnsafeGuaranteedRef { $0.registerCount } }

    @_transparent
    fileprivate var parameterCount: Int { _withUnsafeGuaranteedRef { $0.parameterCount } }

    @_transparent
    fileprivate var entrySteps: Int { _withUnsafeGuaranteedRef { $0.entrySteps } }

    @_transparent
    fileprivate var strict: Bool { _withUnsafeGuaranteedRef { $0.strict } }

    @_transparent
    fileprivate var needsReceiver: Bool { _withUnsafeGuaranteedRef { $0.needsReceiver } }

    @_transparent
    fileprivate var words: UnsafePointer<Int32> { _withUnsafeGuaranteedRef { UnsafePointer($0.words) } }

    @_transparent
    fileprivate var wordCount: Int { _withUnsafeGuaranteedRef { $0.wordCount } }

    @_transparent
    fileprivate var jitEntry: UnsafeRawPointer? { _withUnsafeGuaranteedRef { $0.jitEntry } }

    @_transparent
    fileprivate var jitTier2Entry: UnsafeRawPointer? { _withUnsafeGuaranteedRef { $0.jitTier2Entry } }

    @_transparent
    fileprivate var jitIsSmallLeaf: Bool { _withUnsafeGuaranteedRef { $0.jitIsSmallLeaf } }

    @_transparent
    fileprivate var callCount: UInt32 { _withUnsafeGuaranteedRef { $0.callCount } }

    @_transparent
    fileprivate func bumpCallCount() -> UInt32 {
        _withUnsafeGuaranteedRef { code in
            let next = code.callCount &+ 1
            code.callCount = next
            return next
        }
    }

    /// The constants, read caches and variables of the code, and its first instruction.
    @_transparent
    fileprivate var tables:
        (
            UnsafeRawPointer, UnsafeMutableRawPointer, UnsafeMutableRawPointer, UnsafePointer<Int32>
        )
    {
        _withUnsafeGuaranteedRef { code in
            (
                UnsafeRawPointer(code.constants), UnsafeMutableRawPointer(code.readCaches.start),
                UnsafeMutableRawPointer(code.variables.start), UnsafePointer(code.words)
            )
        }
    }
}
