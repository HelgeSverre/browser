import Platform

/// How functions that run as bytecode are entered and left.
///
/// A call has a window of registers that hold the function, the receiver and the arguments. The registers of
/// the function that is called start with this window, so its arguments are in place. One call inside of
/// `execute` therefore takes a frame and registers, but no room on the native stack.
///
/// The function in the first register keeps its syntax, its code and its closure alive. When a function
/// leaves, its registers hold plain values, and so do all registers in use above those of its caller.
extension JSInterpreter {
    // MARK: Calls from other code

    /// Calls a function with a list of arguments.
    func run(
        _ code: JSBytecode,
        _ function: JSObject,
        this: JSValue,
        _ arguments: [JSValue],
        newTarget: JSObject?,
        flags: JSFrame.Flags = .none
    ) throws -> JSValue {
        let count =
            code.entry.takesEveryArgument ? arguments.count : min(arguments.count, code.parameterCount)
        return try run(code, function, count: count, newTarget: newTarget, flags: flags) { window in
            for index in 0..<count { (window + index).initialize(to: arguments[index]) }
            return this
        }
    }

    /// If this function unconditionally returns a single primitive constant without touching `this`,
    /// arguments, scope, or exception handlers, returns that constant value.
    @inline(__always)
    static func constantReturnValue(of code: JSBytecode) -> JSValue? {
        guard code.isPlainGetter, code.environment == nil, code.handlers.count == 0 else { return nil }
        let words = code.words
        let count = code.wordCount
        if count >= 5,
            words[0] == Int32(JSOpcode.loadConstant.rawValue),
            words[3] == Int32(JSOpcode.return.rawValue),
            words[1] == words[4]
        {
            let index = Int(words[2])
            if index >= 0, index < code.constantCount { return code.constants[index] }
        } else if count >= 4,
            words[2] == Int32(JSOpcode.return.rawValue),
            words[1] == words[3]
        {
            switch words[0] {
            case Int32(JSOpcode.loadUndefined.rawValue): return .undefined
            case Int32(JSOpcode.loadNull.rawValue): return .null
            case Int32(JSOpcode.loadTrue.rawValue): return .boolean(true)
            case Int32(JSOpcode.loadFalse.rawValue): return .boolean(false)
            default: break
            }
        }
        return nil
    }

    /// Calls a function for one element of a collection. A function that a script defines usually takes the
    /// arguments without a list.
    @inline(__always)
    func callBack(
        _ function: JSValue,
        this: JSValue,
        count: Int,
        _ argument: (Int) -> JSValue
    ) throws -> JSValue {
        if case .object(let object) = function, let code = try object.enteredCode ?? codeOfCallback(object) {
            return try code._withUnsafeGuaranteedRef { code in
                if let constant = Self.constantReturnValue(of: code) {
                    try charge(code.entrySteps)
                    return constant
                }
                let count = code.entry.takesEveryArgument ? count : min(count, code.parameterCount)
                return try run(code, object, count: count) { registers in
                    for index in 0..<count { (registers + index).initialize(to: argument(index)) }
                    return this
                }
            }
        }
        return try call(function, this: this, (0..<count).map(argument))
    }

    /// The code of a function that no call has entered yet, or nil if it is called some other way.
    @inline(never)
    private func codeOfCallback(_ function: JSObject) throws -> Unmanaged<JSBytecode>? {
        guard let node = function.asFunction?.node, node.kind == .normal else { return nil }
        return try enterableCode(of: function)
    }

    /// Calls a function for an element of an array, the way most methods of arrays do.
    func callBack(
        _ function: JSValue,
        this: JSValue,
        _ value: JSValue,
        _ index: Double,
        _ array: JSObject
    ) throws -> JSValue {
        try callBack(function, this: this, count: 3) { position in
            switch position {
            case 0: value
            case 1: .number(index)
            default: .object(array)
            }
        }
    }

    /// Reusable frame-stack window for repeated calls to a single JS callback function.
    /// Lives strictly on the stack for the duration of `withCallbackSession`.
    struct JSCallbackSession {
        let interpreterRef: Unmanaged<JSInterpreter>
        let reserved: UnsafeMutablePointer<JSValue>
        let totalSize: Int
        let functionPtr: UnsafePointer<JSValue>
        let thisPtr: UnsafePointer<JSValue>
        let objectRef: Unmanaged<JSObject>?
        let codeRef: Unmanaged<JSBytecode>?
        let resultSlot: UnsafeMutablePointer<JSValue>
        let window: UnsafeMutablePointer<JSValue>
        let thisSlot: UnsafeMutablePointer<JSValue>
        let arguments: UnsafeMutablePointer<JSValue>
        let callerTop: UnsafeMutablePointer<JSValue>
        let caller: JSFramePointer?
        let frame: JSFramePointer?
        let closureRaw: UnsafeMutableRawPointer?
        let codeWords: UnsafePointer<Int32>?
        let takesAll: Bool
        let paramCount: Int
        let isPlainCall: Bool
        let callerDepth: Int
        let callerStrict: Bool
        let calleeStrict: Bool
        let sourceDepth: Int
        let entrySteps: Int
        let thisWords: JSValueWords
        let thisIsUndefined: Bool
        let thisIsPlain: Bool

        @inline(__always)
        func invoke(
            _ count: Int,
            _ fill: (UnsafeMutablePointer<JSValue>, Int) -> Void
        ) throws -> UnsafeMutablePointer<JSValue> {
            let interpreter = interpreterRef.takeUnretainedValue()
            guard let codeRef, let objectRef else {
                return try invokeFallback(count, fill)
            }
            let used = takesAll ? count : min(count, paramCount)
            if isPlainCall {
                if window.isPlain { window.initialize(to: .object(objectRef.takeUnretainedValue())) }
                if !thisIsUndefined {
                    if thisIsPlain {
                        thisSlot.words.pointee = thisWords
                    } else {
                        thisSlot.initialize(to: thisPtr.pointee)
                    }
                }
                fill(arguments, used)
                let state = interpreter.executionState
                let frame = self.frame.unsafelyUnwrapped
                state.pointee.frameStack.enter(frame)
                frame.start(
                    codeRef,
                    at: codeWords.unsafelyUnwrapped,
                    registers: arguments,
                    scope: closureRaw.unsafelyUnwrapped,
                    flags: .isEntry,
                    callerIsStrict: callerStrict,
                    callerStep: 4,
                    callerTop: callerTop,
                    result: resultSlot,
                    caller: caller,
                    sourceDepth: sourceDepth
                )
                state.pointee.callDepth = callerDepth &+ 1
                state.pointee.strict = calleeStrict
                state.pointee.frame = frame
                do {
                    try interpreter.charge(entrySteps)
                    try interpreter.execute(frame)
                } catch {
                    interpreter.snapshotUnwinding()
                    interpreter.unwind(to: caller)
                    throw error
                }
                return resultSlot
            }
            return try invokeGeneralBytecode(used, fill)
        }

        @inline(never)
        private func invokeGeneralBytecode(
            _ used: Int,
            _ fill: (UnsafeMutablePointer<JSValue>, Int) -> Void
        ) throws -> UnsafeMutablePointer<JSValue> {
            let interpreter = interpreterRef.takeUnretainedValue()
            if window.isPlain {
                window.initialize(to: .object(objectRef.unsafelyUnwrapped.takeUnretainedValue()))
            }
            thisSlot.store(thisPtr.pointee)
            fill(arguments, used)
            do {
                let frame = try interpreter.push(
                    codeRef.unsafelyUnwrapped,
                    window,
                    used,
                    result: resultSlot,
                    flags: .isEntry,
                    steps: 0,
                    newTarget: nil
                )
                try interpreter.execute(frame)
            } catch {
                interpreter.snapshotUnwinding()
                interpreter.unwind(to: caller)
                throw error
            }
            interpreter.executionState.pointee.frameStack.top = callerTop
            return resultSlot
        }

        @inline(never)
        private func invokeFallback(
            _ count: Int,
            _ fill: (UnsafeMutablePointer<JSValue>, Int) -> Void
        ) throws -> UnsafeMutablePointer<JSValue> {
            let interpreter = interpreterRef.takeUnretainedValue()
            var values: [JSValue] = []
            values.reserveCapacity(count)
            if count > 0 {
                withUnsafeTemporaryAllocation(of: JSValue.self, capacity: count) { buffer in
                    let start = buffer.baseAddress.unsafelyUnwrapped
                    start.initialize(repeating: .undefined, count: count)
                    fill(start, count)
                    for index in 0..<count { values.append((start + index).move()) }
                }
            }
            let returned = try interpreter.call(functionPtr.pointee, this: thisPtr.pointee, values)
            resultSlot.store(returned)
            return resultSlot
        }
    }

    /// Runs `body` with a reusable frame-stack window for repeated calls to the same callback function.
    /// Avoids re-resolving bytecode, re-checking the native stack, and re-reserving registers per element.
    @inline(__always)
    func withCallback(
        _ function: JSValue,
        this: JSValue,
        maxArguments: Int,
        _ body: ((Int, (UnsafeMutablePointer<JSValue>, Int) -> Void) throws -> JSValue) throws -> Void
    ) throws {
        let session = try startCallbackSession(function, this: this, maxArguments: maxArguments)
        defer { endCallbackSession(session) }
        try body { count, fill in
            try session.invoke(count, fill).take()
        }
    }

    /// Runs `body` with a reusable `JSCallbackSession`, exposing `session.resultSlot` directly so
    /// callers can inspect or move plain and object results without copying `JSValue` by value.
    @inline(__always)
    func withCallbackSession(
        _ function: JSValue,
        this: JSValue,
        maxArguments: Int,
        _ body: (JSCallbackSession) throws -> Void
    ) throws {
        let session = try startCallbackSession(function, this: this, maxArguments: maxArguments)
        defer { endCallbackSession(session) }
        try body(session)
    }

    @inline(never)
    func startCallbackSession(
        _ function: JSValue,
        this: JSValue,
        maxArguments: Int
    ) throws -> JSCallbackSession {
        let interpreterRef = Unmanaged.passUnretained(self)
        let state = executionState
        guard case .object(let object) = function,
            let codeRef = try object.enteredCode ?? codeOfCallback(object)
        else {
            // Layout from `reserved`: [0] resultSlot, [1] savedThis, [2] savedFunction
            let reserved = try state.pointee.frameStack.reserve(3)
            let resultSlot = reserved
            let savedThis = reserved + 1
            let savedFunction = reserved + 2
            savedThis.initialize(to: this)
            savedFunction.initialize(to: function)
            return JSCallbackSession(
                interpreterRef: interpreterRef,
                reserved: reserved,
                totalSize: 3,
                functionPtr: UnsafePointer(savedFunction),
                thisPtr: UnsafePointer(savedThis),
                objectRef: nil,
                codeRef: nil,
                resultSlot: resultSlot,
                window: resultSlot,
                thisSlot: resultSlot,
                arguments: resultSlot,
                callerTop: reserved + 3,
                caller: state.pointee.frame,
                frame: nil,
                closureRaw: nil,
                codeWords: nil,
                takesAll: true,
                paramCount: maxArguments,
                isPlainCall: false,
                callerDepth: 0,
                callerStrict: false,
                calleeStrict: false,
                sourceDepth: 0,
                entrySteps: 0,
                thisWords: JSValueWords(payload: 0, upper: 0, high: 0, tag: JSValueWords.undefinedTag),
                thisIsUndefined: true,
                thisIsPlain: true
            )
        }
        return try codeRef._withUnsafeGuaranteedRef { code in
            let takesAll = code.entry.takesEveryArgument
            let paramCount = code.parameterCount
            let maxCount = takesAll ? maxArguments : min(maxArguments, paramCount)
            let registerCount = code.registerCount
            // Layout from `reserved`:
            //   [0]    = resultSlot
            //   [1]    = savedThis (keeps non-plain `this` rooted across calls)
            //   [2]    = window[0] (callee function, preserved by `runLeaving`)
            //   [3]    = window[1] (per-call `this`)
            //   [4...] = registers[0 ..< max(maxCount, registerCount)]
            let registersOffset = 2 &- JSBytecode.functionRegister
            let totalSize = registersOffset &+ max(maxCount, registerCount)
            try checkStack()
            let callerDepth = state.pointee.callDepth
            let thisWords: JSValueWords
            let thisIsObject: Bool
            (thisWords, thisIsObject) = withUnsafePointer(to: this) { ptr in
                (ptr.words.pointee, ptr.isObject)
            }
            let isPlainCall =
                code.isCalledPlainly || (code.isCalledPlainlyOnObjects && thisIsObject)
            if isPlainCall, callerDepth >= limits.maximumCallDepth { try failAtMaximumDepth() }
            let caller = state.pointee.frame
            let reserved = try state.pointee.frameStack.reserve(totalSize)
            let resultSlot = reserved
            let savedThis = reserved + 1
            let window = reserved + 2
            let thisSlot = window + 1
            let arguments = reserved + registersOffset
            let callerTop = reserved + totalSize
            let thisIsPlain = thisWords.isReferenceFree
            let thisIsUndefined = thisWords.isUndefined
            if !thisIsPlain || !isPlainCall { savedThis.initialize(to: this) }

            let frame: JSFramePointer?
            let closureRaw: UnsafeMutableRawPointer?
            let codeWords: UnsafePointer<Int32>?
            if isPlainCall {
                do {
                    let allocatedFrame = try state.pointee.frameStack.push()
                    state.pointee.frameStack.leave(allocatedFrame)
                    frame = allocatedFrame
                } catch {
                    state.pointee.frameStack.release(reserved, count: totalSize)
                    throw error
                }
                window.initialize(to: .object(object))
                closureRaw = object.closureToEnter
                codeWords = UnsafePointer(code.words)
            } else {
                frame = nil
                closureRaw = nil
                codeWords = nil
            }
            return JSCallbackSession(
                interpreterRef: interpreterRef,
                reserved: reserved,
                totalSize: totalSize,
                functionPtr: UnsafePointer(window),
                thisPtr: UnsafePointer(savedThis),
                objectRef: .passUnretained(object),
                codeRef: codeRef,
                resultSlot: resultSlot,
                window: window,
                thisSlot: thisSlot,
                arguments: arguments,
                callerTop: callerTop,
                caller: caller,
                frame: frame,
                closureRaw: closureRaw,
                codeWords: codeWords,
                takesAll: takesAll,
                paramCount: paramCount,
                isPlainCall: isPlainCall,
                callerDepth: callerDepth,
                callerStrict: state.pointee.strict,
                calleeStrict: code.strict,
                sourceDepth: state.pointee.sourceDepth,
                entrySteps: code.entrySteps,
                thisWords: thisWords,
                thisIsUndefined: thisIsUndefined,
                thisIsPlain: thisIsPlain
            )
        }
    }

    @inline(__always)
    func endCallbackSession(_ session: JSCallbackSession) {
        executionState.pointee.frameStack.release(session.reserved, count: session.totalSize)
    }

    /// Calls a function after `fill` has put `count` arguments in registers. It returns the receiver.
    @inline(__always)
    func run(
        _ code: JSBytecode,
        _ function: JSObject,
        count: Int,
        newTarget: JSObject? = nil,
        flags: JSFrame.Flags = .none,
        fill: (UnsafeMutablePointer<JSValue>) throws -> JSValue
    ) throws -> JSValue {
        let size = count &- JSBytecode.functionRegister
        let window = try executionState.pointee.frameStack.reserve(size)
        do {
            window.initialize(to: .object(function))
            let this = try fill(window - JSBytecode.functionRegister)
            (window + 1).initialize(to: this)
            let result = try run(
                Unmanaged.passUnretained(code),
                window,
                count,
                newTarget: newTarget,
                flags: flags.union(.isEntry)
            )
            // The function has left plain values.
            executionState.pointee.frameStack.top = window
            return result
        } catch {
            executionState.pointee.frameStack.release(window, count: size)
            throw error
        }
    }

    /// Runs a zero-argument JS function into `destination` without closure capture or intermediate
    /// `JSObject` / `JSValue` copies.
    @inline(__always)
    func runNoArgs(
        _ code: Unmanaged<JSBytecode>,
        function: Unmanaged<JSObject>,
        this: Unmanaged<JSObject>,
        into destination: UnsafeMutablePointer<JSValue>
    ) throws {
        let size = -JSBytecode.functionRegister
        let window = try executionState.pointee.frameStack.reserve(size)
        do {
            window.initialize(to: .object(function.takeUnretainedValue()))
            (window + 1).initialize(to: .object(this.takeUnretainedValue()))
            let result = try run(code, window, 0, newTarget: nil, flags: .isEntry)
            executionState.pointee.frameStack.top = window
            destination.initialize(to: result)
        } catch {
            executionState.pointee.frameStack.release(window, count: size)
            throw error
        }
    }

    /// Runs the function of a window and returns its value.
    @inline(never)
    private func run(
        _ code: Unmanaged<JSBytecode>,
        _ window: UnsafeMutablePointer<JSValue>,
        _ count: Int,
        newTarget: JSObject?,
        flags: JSFrame.Flags
    ) throws -> JSValue {
        // Calls inside the loop take no room on the native stack, but the loop itself does.
        try checkStack()
        let caller = executionState.pointee.frame
        do {
            let frame = try push(
                code,
                window,
                count,
                result: window,
                flags: flags,
                steps: 0,
                newTarget: newTarget
            )
            try execute(frame)
        } catch {
            // No handler of the functions that have run has taken the error. The one whose start
            // failed has run no instruction.
            snapshotUnwinding()
            unwind(to: caller)
            throw error
        }
        return window.take()
    }

    // MARK: Frames

    /// Words to advance the caller's instruction pointer after a call instruction at `pc`.
    @inline(__always)
    func callStep(of pc: UnsafePointer<Int32>) -> Int {
        UInt8(truncatingIfNeeded: pc.pointee) == JSOpcode.callNamed.rawValue
            ? JSBytecode.callNamedLength : JSBytecode.callLength
    }

    @inline(__always)
    private func push(
        _ code: Unmanaged<JSBytecode>,
        _ window: UnsafeMutablePointer<JSValue>,
        _ count: Int,
        result: UnsafeMutablePointer<JSValue>,
        flags: JSFrame.Flags,
        steps: Int,
        newTarget: JSObject?,
        callerStep: UInt8 = 4
    ) throws -> JSFramePointer {
        if code._withUnsafeGuaranteedRef({
            ($0.isCalledPlainly || $0.isCalledPlainlyOnObjects && (window + 1).isObject)
                && (newTarget == nil || $0.entry.newTargetRegister == nil)
        }) {
            return try pushFrame(
                code,
                window,
                count,
                result: result,
                flags: flags,
                steps: steps,
                callerStep: callerStep
            )
        }
        return try prepareFrame(
            code,
            window,
            count,
            result: result,
            flags: flags,
            steps: steps,
            newTarget: newTarget,
            callerStep: callerStep
        )
    }

    /// Makes a window the registers of its function and charges `steps` besides those of the function.
    @inline(__always)
    private func pushFrame(
        _ code: Unmanaged<JSBytecode>,
        _ window: UnsafeMutablePointer<JSValue>,
        _ count: Int,
        result: UnsafeMutablePointer<JSValue>,
        flags: JSFrame.Flags,
        steps: Int,
        callerStep: UInt8 = 4
    ) throws -> JSFramePointer {
        let state = executionState
        let depth = state.pointee.callDepth
        if depth >= limits.maximumCallDepth { try failAtMaximumDepth() }
        let registers = window - JSBytecode.functionRegister
        return try code._withUnsafeGuaranteedRef { code in
            let end = registers + code.registerCount
            try state.pointee.frameStack.reach(end)
            let frame = try state.pointee.frameStack.push()
            // The registers behind the parameters start as `undefined`. Those that the caller has used
            // before can hold any value, and those above have none.
            let top = state.pointee.frameStack.top
            let used = min(top, end)
            var register = registers + min(count, code.parameterCount)
            while register < used {
                register.store(.undefined)
                register += 1
            }
            while register < end {
                register.initialize(to: .undefined)
                register += 1
            }
            if count > code.registerCount { clear(end, count: count &- code.registerCount) }
            state.pointee.frameStack.top = max(top, end)
            // The window keeps the function, which keeps the closure.
            let closure = window.knownObject._withUnsafeGuaranteedRef {
                unsafeDowncast($0, to: JSFunction.self).closureRef.unsafelyUnwrapped.toOpaque()
            }
            frame.start(
                Unmanaged.passUnretained(code),
                at: UnsafePointer(code.words),
                registers: registers,
                scope: closure,
                flags: flags,
                callerIsStrict: state.pointee.strict,
                callerStep: callerStep,
                callerTop: top,
                result: result,
                caller: state.pointee.frame,
                sourceDepth: state.pointee.sourceDepth
            )
            state.pointee.callDepth = depth &+ 1
            state.pointee.strict = code.strict
            state.pointee.frame = frame
            try charge(steps &+ code.entrySteps)
            return frame
        }
    }

    @inline(never)
    private func failAtMaximumDepth() throws { throw JSError.range("maximumCallDepth reached") }

    /// The same for a function that needs more than its registers.
    @inline(never)
    private func prepareFrame(
        _ code: Unmanaged<JSBytecode>,
        _ window: UnsafeMutablePointer<JSValue>,
        _ count: Int,
        result: UnsafeMutablePointer<JSValue>,
        flags: JSFrame.Flags,
        steps: Int,
        newTarget: JSObject?,
        callerStep: UInt8 = 4
    ) throws -> JSFramePointer {
        let entry = code._withUnsafeGuaranteedRef { $0.entry }
        guard entry.isCallable || newTarget != nil else {
            throw JSError.type("a class constructor cannot be invoked without 'new'")
        }
        let registers = window - JSBytecode.functionRegister
        let arguments = entry.takesArguments ? makeArguments(of: window, count, entry) : nil
        var rest: JSObject?
        if entry.takesRest {
            // The arguments without a parameter move to the array.
            let named = code._withUnsafeGuaranteedRef { $0.parameterCount }
            rest = makeArray(taking: registers + named, count: max(count - named, 0))
        }
        let frame = try pushFrame(
            code,
            window,
            count,
            result: result,
            flags: flags,
            steps: steps,
            callerStep: callerStep
        )
        try code._withUnsafeGuaranteedRef { code in
            if code.needsReceiver, !code.strict {
                let this = registers + JSBytecode.thisRegister
                this.store(try receiver(this.pointee, strict: false))
            }
            if code.environment != nil { enterEnvironment(frame, newTarget: newTarget) }
            if let register = entry.newTargetRegister, let newTarget {
                (registers + register).initialize(to: .object(newTarget))
            }
            if let rest { (registers + code.parameterCount).initialize(to: .object(rest)) }
            guard let arguments else { return }
            if entry.mirrorsParameters, let node = window.pointee.scriptNode {
                mirror(node, in: frame.pointee.environment, arguments, count: count)
            }
            (registers + code.parameterCount + (entry.takesRest ? 1 : 0)).initialize(to: .object(arguments))
        }
        return frame
    }

    /// The arguments object for a window. The arguments without a parameter move there.
    private func makeArguments(
        of window: UnsafeMutablePointer<JSValue>,
        _ count: Int,
        _ entry: JSBytecodeEntry
    ) -> JSObject? {
        guard window.isObject else { return nil }
        return window.knownObject._withUnsafeGuaranteedRef { function in
            guard let node = function.asFunction?.node else { return nil }
            let start = window - JSBytecode.functionRegister
            let isStrict = node.strict || node.formals != nil
            let values = UnsafeBufferPointer(start: UnsafePointer(start), count: count)
            return makeArguments(values, callee: isStrict ? nil : function)
        }
    }

    /// Makes registers plain.
    @inline(never)
    func clear(_ registers: UnsafeMutablePointer<JSValue>, count: Int) {
        for index in 0..<count { (registers + index).store(.undefined) }
    }

    /// Ends the function that returns the operand of an instruction. Returns the frame of its caller, or nil
    /// if other code has called the function.
    @inline(never)
    func leave(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws -> JSFramePointer? {
        // The loop has no values of its own, so the value moves as plain memory.
        let source = register(1, frame, pc)
        let value = source.words.pointee
        source.initialize(to: .undefined)
        let flags = frame.pointee.flags.rawValue
        if frame.pointee.scopeDepth != 0 || flags & ~JSFrame.Flags.isEntry.rawValue != 0 {
            if let caller = leaveConstructor(frame, value) { return caller }
            return try leaveSpecially(frame, value)
        }
        let result = frame.pointee.result
        let step = Int(frame.pointee.callerStep)
        let caller = pop(frame)
        if !result.isPlain { result.end() }
        result.words.pointee = value
        guard flags == 0, let caller else { return nil }
        caller.pointee.instruction = caller.pointee.instruction.unsafelyUnwrapped + step
        return caller
    }

    /// Ends a constructor that has no records of its own and returns the object that it has made. Does
    /// nothing and returns nil if the constructor needs more than that.
    private func leaveConstructor(_ frame: JSFramePointer, _ value: JSValueWords) -> JSFramePointer? {
        let flags = frame.pointee.flags
        let this = frame.pointee.registers + JSBytecode.thisRegister
        guard frame.pointee.scopeDepth == 0, flags.contains(.constructs), !flags.contains(.isEntry),
            value.isPlain, !flags.contains(.isDerived) || value.isUndefined, this.isObject
        else { return nil }
        if flags.contains(.isNewTarget) {
            (this - 1).knownObject._withUnsafeGuaranteedRef { constructor in
                let node = unsafeDowncast(constructor, to: JSFunction.self).nodeRef
                this.knownObject._withUnsafeGuaranteedRef { object in
                    node?._withUnsafeGuaranteedRef { node in
                        if !object.matchesInstanceLayout(of: node) { node.noteInstance(object) }
                    }
                }
            }
        }
        let object = this.words.pointee
        this.initialize(to: .undefined)
        let result = frame.pointee.result
        let step = Int(frame.pointee.callerStep)
        guard let caller = pop(frame) else { return nil }
        if !result.isPlain { result.end() }
        result.words.pointee = object
        caller.pointee.instruction = caller.pointee.instruction.unsafelyUnwrapped + step
        return caller
    }

    /// The same for a function with environment records and for a constructor.
    @inline(never)
    private func leaveSpecially(_ frame: JSFramePointer, _ words: JSValueWords) throws -> JSFramePointer? {
        var value = words
        var result = withUnsafeMutablePointer(to: &value) { pointer in
            pointer.withMemoryRebound(to: JSValue.self, capacity: 1) { $0.move() }
        }
        let flags = frame.pointee.flags
        let target = frame.pointee.result
        let step = Int(frame.pointee.callerStep)
        if flags.isProxyTrap {
            if frame.pointee.scopeDepth > 0 { leaveScopes(frame) }
            frame.pointee.flags = frame.pointee.flags.union(.ignoresHandlers)
            let proxyTarget = frame.pointee.callerTop.unsafelyUnwrapped.knownObject.takeUnretainedValue()
            let caller = frame.pointee.caller.unsafelyUnwrapped
            let callerPC = caller.pointee.instruction.unsafelyUnwrapped
            let callerCode = bytecode(of: caller)
            if flags.contains(.isProxyGet) {
                if !(proxyTarget.storesEveryNamedProperty && proxyTarget.shape.flags.contains(.allPlain)) {
                    let key = JSPropertyKey.string(callerCode.names[callerPC[3]].pointee.text)
                    try checkProxyGetInvariant(target: proxyTarget, key: key, result: result)
                }
                _ = pop(frame)
                if !target.isPlain { target.end() }
                target.initialize(to: result)
            } else if flags.contains(.isProxySet) {
                if JSInterpreter.toBoolean(result) {
                    if !(proxyTarget.storesEveryNamedProperty && proxyTarget.shape.flags.contains(.allPlain))
                    {
                        let key = JSPropertyKey.string(callerCode.names[callerPC[2]].pointee.text)
                        let value = register(3, caller, callerPC).pointee
                        try checkProxySetInvariant(target: proxyTarget, key: key, value: value)
                    }
                } else if frame.pointee.callerIsStrict {
                    let key = JSPropertyKey.string(callerCode.names[callerPC[2]].pointee.text)
                    throw JSError.type("cannot assign to read-only property '\(key)'")
                }
                _ = pop(frame)
            } else {
                let ok = JSInterpreter.toBoolean(result)
                if !ok,
                    !(proxyTarget.storesEveryNamedProperty && proxyTarget.extensible
                        && proxyTarget.shape.flags.contains(.allPlain))
                {
                    let key = try toPropertyKey(register(2, caller, callerPC).pointee)
                    try checkProxyHasInvariant(target: proxyTarget, key: key)
                }
                _ = pop(frame)
                if !target.isPlain { target.end() }
                target.initialize(to: .boolean(ok))
            }
            caller.pointee.instruction = callerPC + step
            return caller
        }
        if flags.contains(.constructs) {
            let registers = frame.pointee.registers
            if case .object = result {
            } else {
                result =
                    flags.contains(.isDerived)
                    ? try constructed(frame, result) : registers[JSBytecode.thisRegister]
                if flags.contains(.isNewTarget) {
                    if case .object(let object) = result {
                        registers[JSBytecode.functionRegister].scriptNode?.noteInstance(object)
                    }
                }
            }
        }
        if frame.pointee.scopeDepth > 0 { leaveScopes(frame) }
        guard let caller = pop(frame) else {
            if !flags.contains(.isSetter) { target.store(result) }
            return nil
        }
        if !flags.contains(.isSetter) {
            if !target.isPlain { target.end() }
            target.initialize(to: result)
        }
        if flags.contains(.isEntry) { return nil }
        caller.pointee.instruction = caller.pointee.instruction.unsafelyUnwrapped + step
        return caller
    }

    /// The object that the constructor of a class that extends another one has made. It has returned
    /// `result`, which is no object.
    private func constructed(_ frame: JSFramePointer, _ result: JSValue) throws -> JSValue {
        // An error is one of the code that has called the constructor.
        frame.pointee.flags = frame.pointee.flags.union(.ignoresHandlers)
        guard case .undefined = result else {
            throw JSError.type("a derived constructor may only return an object or undefined")
        }
        let holdsReceiver = bytecode(of: frame).environment?.pointee.holdsReceiver == true
        let this =
            holdsReceiver
            ? functionScope(of: frame.pointee.environment)?.thisValue
            : frame.pointee.registers[JSBytecode.thisRegister]
        guard case .object? = this else {
            throw JSError.reference("'super' must be called before a derived constructor returns")
        }
        return this ?? .undefined
    }

    /// Makes the registers of a function plain and goes back to its caller.
    @inline(__always)
    @discardableResult
    func pop(_ frame: JSFramePointer) -> JSFramePointer? {
        let state = executionState
        var register =
            frame.pointee.flags.isProxyTrap
            ? frame.pointee.callerTop.unsafelyUnwrapped
            : frame.pointee.registers + JSBytecode.functionRegister
        let end = frame.pointee.registers + frame.pointee.code._withUnsafeGuaranteedRef { $0.registerCount }
        while register < end {
            if !register.isPlain { register.end() }
            register += 1
        }
        state.pointee.frameStack.top = frame.pointee.callerTop.unsafelyUnwrapped
        state.pointee.callDepth = state.pointee.callDepth &- 1
        state.pointee.strict = frame.pointee.callerIsStrict
        let caller = frame.pointee.caller
        state.pointee.frame = caller
        state.pointee.frameStack.pop(frame)
        if !pendingErrors.isEmpty {
            while let last = pendingErrors.last, last.frame >= frame { pendingErrors.removeLast() }
        }
        return caller
    }

    /// Ends the functions that an error has left, down to `caller`.
    @inline(never)
    func unwind(to caller: JSFramePointer?) {
        while let frame = executionState.pointee.frame, frame != caller {
            leaveScopes(frame)
            // A call that failed can have left arguments above the registers of its caller.
            let start =
                frame.pointee.flags.isProxyTrap
                ? frame.pointee.callerTop.unsafelyUnwrapped
                : frame.pointee.registers + JSBytecode.functionRegister
            clear(start, count: executionState.pointee.frameStack.top - start)
            completeCoroutine(of: frame)
            pop(frame)
        }
    }

    // MARK: Instructions

    // Each of these returns the frame to go on in: that of the function it has entered, or the given one if
    // the call is complete.

    @inline(never)
    func call(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws -> JSFramePointer {
        _ = begin(frame, pc)
        let window = register(2, frame, pc)
        (window + 1).store(.undefined)
        return try enter(window, Int(pc[3]), frame, pc, steps: 2)
    }

    @inline(never)
    func callMethod(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws -> JSFramePointer {
        _ = begin(frame, pc)
        return try enter(register(2, frame, pc), Int(pc[3]), frame, pc, steps: 2)
    }

    @inline(never)
    func callNamed(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws -> JSFramePointer {
        _ = begin(frame, pc)
        let window = register(2, frame, pc)
        let receiver = window + 1
        let cache = bytecode(of: frame).readCaches.element(at: pc[5])
        if case .string = receiver.pointee, stringPrototype.shapeID == cache.pointee.ownShape {
            let source = stringPrototype.cachedStorage(at: cache.pointee.ownSlot)
            if source.isObject,
                let direct = source.knownObject._withUnsafeGuaranteedRef({ $0.directBody }),
                callDirectly(direct, executionState, pc, UnsafeMutableRawPointer(frame.pointee.registers))
            {
                frame.pointee.instruction = pc + JSBytecode.callNamedLength
                return frame
            }
        }
        let name = bytecode(of: frame).names[pc[4]]
        let callee = try readNamed(receiver, name, cache)
        window.store(callee)
        if window.isObject,
            let direct = window.knownObject._withUnsafeGuaranteedRef({ $0.directBody }),
            callDirectly(direct, executionState, pc, UnsafeMutableRawPointer(frame.pointee.registers))
        {
            frame.pointee.instruction = pc + JSBytecode.callNamedLength
            return frame
        }
        return try enter(window, Int(pc[3]), frame, pc, steps: 2)
    }

    @inline(__always)
    private func enter(
        _ window: UnsafeMutablePointer<JSValue>,
        _ count: Int,
        _ frame: JSFramePointer,
        _ pc: UnsafePointer<Int32>,
        steps: Int
    ) throws -> JSFramePointer {
        if window.isObject, let code = window.knownObject._withUnsafeGuaranteedRef({ $0.enteredCode }) {
            return try push(
                code,
                window,
                count,
                result: register(1, frame, pc),
                flags: .none,
                steps: steps,
                newTarget: nil,
                callerStep: UInt8(callStep(of: pc))
            )
        }
        return try callOther(window, count, frame, pc, steps: steps)
    }

    /// The code of a function that a call has not entered yet, or nil if it does not run as bytecode.
    func enterableCode(of object: JSObject) throws -> Unmanaged<JSBytecode>? {
        guard let function = object.asFunction, let node = function.node, let closure = function.closure
        else {
            return nil
        }
        if let code = function.code { return code }
        guard !closure.hasWith, let code = try compiledCode(for: node)
        else { return nil }
        function.code = Unmanaged.passUnretained(code)
        return function.code
    }

    /// Calls any value.
    @inline(never)
    private func callOther(
        _ window: UnsafeMutablePointer<JSValue>,
        _ count: Int,
        _ frame: JSFramePointer,
        _ pc: UnsafePointer<Int32>,
        steps: Int
    ) throws -> JSFramePointer {
        guard window.isObject else { throw notCallable(frame, pc) }
        // The window keeps the function until the call is complete.
        let isNative = window.knownObject._withUnsafeGuaranteedRef { $0.asFunction?.isNative == true }
        if isNative {
            if steps > 0 { try charge(steps) }
            if count == 1, let length = pushElement(window) {
                return complete(.number(length), window, frame, pc)
            }
            let called = try window.knownObject._withUnsafeGuaranteedRef { object -> JSFramePointer? in
                let native = unsafeDowncast(object, to: JSNativeFunction.self)
                guard native.forwarding == .none, let body = native.body else { return nil }
                return try call(body, window, count, frame, pc)
            }
            if let called { return called }
            return try forward(window, count, frame, pc)
        }
        guard case .object(let object) = window.pointee, object.isCallable else {
            throw notCallable(frame, pc)
        }
        if let code = try enterableCode(of: object) {
            return try push(
                code,
                window,
                count,
                result: register(1, frame, pc),
                flags: .none,
                steps: steps,
                newTarget: nil,
                callerStep: UInt8(callStep(of: pc))
            )
        }
        if steps > 0 { try charge(steps) }
        return try callWithList(window, count, frame, pc)
    }

    /// Calls a function in the way that takes a list of arguments.
    private func callWithList(
        _ window: UnsafeMutablePointer<JSValue>,
        _ count: Int,
        _ frame: JSFramePointer,
        _ pc: UnsafePointer<Int32>
    ) throws -> JSFramePointer {
        let start = window - JSBytecode.functionRegister
        let values = takeWindow(start, count)
        return complete(try call(window.pointee, this: window[1], values), window, frame, pc)
    }

    /// Carries out `array.push(value)`. Returns the length, or nil if that takes the general function.
    @inline(__always)
    private func pushElement(_ window: UnsafeMutablePointer<JSValue>) -> Double? {
        guard let arrayPush, window.knownObject.toOpaque() == Unmanaged.passUnretained(arrayPush).toOpaque(),
            (window + 1).isObject
        else { return nil }
        let argument = window - JSBytecode.functionRegister
        return (window + 1).knownObject._withUnsafeGuaranteedRef { array in
            guard appendsPlainly(1, to: array) else { return nil }
            // The array takes over the reference of the register.
            array.appendElement(argument.take())
            return Double(array.arrayLength)
        }
    }

    /// Calls an intrinsic with a view of the register window instead of copying into a Swift array.
    @inline(__always)
    private func call(
        _ body: JSBuiltinBody,
        _ window: UnsafeMutablePointer<JSValue>,
        _ count: Int,
        _ frame: JSFramePointer,
        _ pc: UnsafePointer<Int32>
    ) throws -> JSFramePointer {
        try checkStack()
        let arguments = window - JSBytecode.functionRegister
        let buffer = UnsafeBufferPointer(start: UnsafePointer(arguments), count: count)
        let value: JSValue
        do {
            value = try body(self, window[1], buffer, nil)
        } catch {
            if count > 0 {
                for index in 0..<count {
                    let slot = arguments + index
                    if !slot.words.pointee.isReferenceFree { slot.end() }
                }
            }
            throw error
        }
        if count > 0 {
            // Release argument registers so dead objects do not stay rooted in the caller's window.
            for index in 0..<count {
                let slot = arguments + index
                if !slot.words.pointee.isReferenceFree { slot.end() }
            }
        }
        return complete(value, window, frame, pc)
    }

    /// Calls a function whose only effect is another call. The window moves to the function that it calls.
    @inline(never)
    private func forward(
        _ window: UnsafeMutablePointer<JSValue>,
        _ count: Int,
        _ frame: JSFramePointer,
        _ pc: UnsafePointer<Int32>
    ) throws -> JSFramePointer {
        let arguments = window - JSBytecode.functionRegister
        guard case .object(let function) = window.pointee, let native = function.asFunction?.native else {
            throw notCallable(frame, pc)
        }
        switch native.forwarding {
        case .none:
            guard case .bound(let target, let this) = native.callee else { break }
            return try callBound(native, target, this, window, count, frame, pc)
        case .call where window[1].isCallable:
            // The receiver is the function to call, and the first argument is its receiver. Without an
            // argument the function moves down instead: a receiver above the registers of the caller
            // would outlive the call, where nothing ends it.
            guard count > 0 else { return try callInPlace(window, frame, pc) }
            window.store(.undefined)
            return try enter(window + 1, count - 1, frame, pc, steps: 0)
        case .apply where window[1].isCallable:
            guard count > 0 else { return try callInPlace(window, frame, pc) }
            let list = count > 1 && !JSInterpreter.isNullish(arguments[1]) ? (arguments + 1).take() : nil
            window.store(.undefined)
            if count > 2 { clear(arguments + 2, count: count - 2) }
            return try call(window + 1, elementsOf: list, frame, pc)
        case .reflectApply where count == 3 && arguments[0].isCallable:
            let list = (arguments + 2).take()
            clear(window, count: 2)
            return try call(window + 2, elementsOf: list, frame, pc)
        case .resume:
            guard case .object(let iterator) = window[1], let coroutine = resumable(iterator, window) else {
                break
            }
            let value = count > 0 ? arguments.take() : .undefined
            if count > 1 { clear(arguments + 1, count: count - 1) }
            return try enter(coroutine, value, result: register(1, frame, pc))
        case .call, .apply, .reflectApply, .resumeWithReturn, .resumeWithThrow: break
        }
        return try callWithList(window, count, frame, pc)
    }

    /// Calls the receiver of a window as a function without a receiver and without arguments.
    private func callInPlace(
        _ window: UnsafeMutablePointer<JSValue>,
        _ frame: JSFramePointer,
        _ pc: UnsafePointer<Int32>
    ) throws -> JSFramePointer {
        window.store((window + 1).take())
        return try enter(window, 0, frame, pc, steps: 0)
    }

    /// Calls the function of a window whose receiver is in place with the elements of an array-like object, or
    /// without arguments.
    private func call(
        _ window: UnsafeMutablePointer<JSValue>,
        elementsOf list: JSValue?,
        _ frame: JSFramePointer,
        _ pc: UnsafePointer<Int32>
    ) throws -> JSFramePointer {
        guard let list else { return try call(window, [], frame, pc) }
        guard case .object(let array) = list, array.kind == .array, !array.hasStoredNames,
            array.elements.isComplete, window.isObject,
            window.knownObject._withUnsafeGuaranteedRef({ $0.enteredCode }) != nil
        else { return try call(window, self.list(fromArrayLike: list), frame, pc) }
        let arguments = window - JSBytecode.functionRegister
        let count = array.elements.count
        try executionState.pointee.frameStack.grow(to: arguments + count)
        for index in 0..<count { (arguments + index).store(array.elements[index]) }
        return try enter(window, count, frame, pc, steps: 0)
    }

    /// Calls the function of a window whose receiver is in place with a list of arguments.
    private func call(
        _ window: UnsafeMutablePointer<JSValue>,
        _ values: [JSValue],
        _ frame: JSFramePointer,
        _ pc: UnsafePointer<Int32>
    ) throws -> JSFramePointer {
        if case .object(let object) = window.pointee, let body = object.builtinBody {
            try checkStack()
            let value = try values.withUnsafeBufferPointer { try body(self, window[1], $0, nil) }
            return complete(value, window, frame, pc)
        }
        let arguments = window - JSBytecode.functionRegister
        try executionState.pointee.frameStack.grow(to: arguments + values.count)
        for index in 0..<values.count { (arguments + index).store(values[index]) }
        return try enter(window, values.count, frame, pc, steps: 0)
    }

    private func callBound(
        _ native: JSNativeFunction,
        _ target: JSObject,
        _ this: JSValue,
        _ window: UnsafeMutablePointer<JSValue>,
        _ count: Int,
        _ frame: JSFramePointer,
        _ pc: UnsafePointer<Int32>
    ) throws -> JSFramePointer {
        let arguments = window - JSBytecode.functionRegister
        let added = native.boundArguments.count
        try executionState.pointee.frameStack.grow(to: arguments + count + added)
        if added > 0 {
            for index in (0..<count).reversed() {
                (arguments + index + added).store((arguments + index).take())
            }
            for index in 0..<added { (arguments + index).store(native.boundArguments[index]) }
        }
        (window + 1).store(this)
        // This can release the bound function, which `native` holds for the caller.
        window.store(.object(target))
        return try enter(window, count + added, frame, pc, steps: 0)
    }

    /// Stores the value of a call that other code has carried out. The function and the receiver stay in
    /// the window, as they do after a function that the instructions have entered: a loop that calls the
    /// same method of the same value again finds them in place.
    @inline(__always)
    private func complete(
        _ value: JSValue,
        _ window: UnsafeMutablePointer<JSValue>,
        _ frame: JSFramePointer,
        _ pc: UnsafePointer<Int32>
    ) -> JSFramePointer {
        register(1, frame, pc).store(value)
        frame.pointee.instruction = pc + callStep(of: pc)
        return frame
    }

    private func notCallable(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) -> JSError {
        let callee = bytecode(of: frame).callee(of: pc)
        return .type("\(callee.map(JSInterpreter.describe) ?? "value") is not a function")
    }

    @inline(never)
    func callWithSpread(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws -> JSFramePointer {
        _ = begin(frame, pc)
        let window = register(2, frame, pc)
        let first = window - JSBytecode.functionRegister
        let isRawSingleSpread = pc[3] == 0
        let count: Int
        if isRawSingleSpread {
            guard let array = pristineArray(first.pointee, reading: 0), array.elements.isComplete else {
                let values = try iterate(first.take())
                guard window.isObject && window.knownObject._withUnsafeGuaranteedRef({ $0.isCallable }) else {
                    throw notCallable(frame, pc)
                }
                try charge(2)
                return try call(window, values, frame, pc)
            }
            guard window.isObject && window.knownObject._withUnsafeGuaranteedRef({ $0.isCallable }) else {
                throw notCallable(frame, pc)
            }
            try charge(2)
            count = array.elements.count
        } else {
            guard window.isObject && window.knownObject._withUnsafeGuaranteedRef({ $0.isCallable }) else {
                throw notCallable(frame, pc)
            }
            try charge(2)
            if first.isObject,
                let builtCount = first.knownObject._withUnsafeGuaranteedRef({ built -> Int? in
                    guard built.kind == .array, !built.isProxy, built.elements.isComplete else { return nil }
                    return built.elements.count
                })
            {
                count = builtCount
            } else {
                return try call(window, takeSpread(window), frame, pc)
            }
        }
        try executionState.pointee.frameStack.grow(to: first + max(count, 1))
        // Take ownership of the spread source while copying its elements into registers.
        var held = first.take()
        if count > 0, case .object(let source) = held { copyElements(of: source, count, to: first) }
        // Recycle temporary spread literal arrays directly instead of dropping them to malloc/free.
        if !isRawSingleSpread, case .object(var source) = held {
            held = .undefined
            if isKnownUniquelyReferenced(&source), source.isPoolable, source.realm === realm,
                realm.allowsObjectPooling
            {
                realm.recycle(source)
            }
        }
        return try enter(window, count, frame, pc, steps: 0)
    }

    @inline(never)
    func applyElements(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws -> JSFramePointer {
        // The number of arguments before the array.
        let leading = begin(frame, pc) == .applyElements ? 1 : 2
        let window = register(2, frame, pc)
        let count = Int(pc[3])
        if window.isObject, (window + leading).isObject {
            let forwarding = window.knownObject._withUnsafeGuaranteedRef { $0.asFunction?.forwarding }
            let isCallable = (window + leading).knownObject._withUnsafeGuaranteedRef { $0.isCallable }
            if isCallable, forwarding == (leading == 1 ? .apply : .reflectApply) {
                window.store(.undefined)
                if leading == 2 { (window + 1).store(.undefined) }
                return try enter(window + leading, count - leading, frame, pc, steps: 2)
            }
        }
        let elements = window - JSBytecode.functionRegister + leading
        let list = makeArray(taking: elements, count: count - leading)
        try executionState.pointee.frameStack.grow(to: elements + 1)
        elements.store(.object(list))
        return try callOther(window, leading + 1, frame, pc, steps: 2)
    }

    /// Copies the first `count` elements of an array without holes to the registers from `first` on, which
    /// are in use.
    @inline(__always)
    func copyElements(of source: JSObject, _ count: Int, to first: UnsafeMutablePointer<JSValue>) {
        guard let base = source.elements.buffer.baseAddress else { return }
        if !source.holdsObjects {
            for index in 0..<count {
                let destination = first + index
                let element = base + index
                if element.holdsPlainData, destination.isPlain {
                    destination.words.pointee = element.words.pointee
                } else {
                    destination.store(element.pointee)
                }
            }
        } else {
            for index in 0..<count { (first + index).store(base[index]) }
        }
    }

    /// The elements of the array in the first argument of a window.
    private func takeSpread(_ window: UnsafeMutablePointer<JSValue>) -> [JSValue] {
        guard case .object(let array) = (window - JSBytecode.functionRegister).take() else { return [] }
        return array.elements.values
    }

    @inline(never)
    func matchPattern(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws -> Bool {
        _ = begin(frame, pc)
        let window = register(2, frame, pc)
        let pattern = bytecode(of: frame).patterns[pc[4]].pointee
        guard let result = try matchLiteral(window.pointee, window[1], .regExp(pattern)) else { return false }
        register(1, frame, pc).store(result)
        return true
    }

    // MARK: Construction

    /// `new` and `super()`. The window of a `super()` has the `new.target` in front of the arguments.
    @inline(never)
    func construct(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws -> JSFramePointer {
        let opcode = begin(frame, pc)
        let window = register(2, frame, pc)
        let count = Int(pc[3])
        switch opcode {
        case .construct:
            return try construct(window, count, of: nil, frame, pc)
        case .constructWithSpread:
            return try construct(window, elements: takeSpread(window), of: nil, frame, pc)
        default:
            // The constructor keeps its `new.target` in another register, or in its record.
            guard let target = (window + 1).unretainedObject else { return frame }
            return try target._withUnsafeGuaranteedRef { target in
                if opcode == .superCall { return try construct(window, count, of: target, frame, pc) }
                return try construct(window, elements: takeSpread(window), of: target, frame, pc)
            }
        }
    }

    /// Constructs an object with the arguments of a list.
    private func construct(
        _ window: UnsafeMutablePointer<JSValue>,
        elements values: [JSValue],
        of newTarget: JSObject?,
        _ frame: JSFramePointer,
        _ pc: UnsafePointer<Int32>
    ) throws -> JSFramePointer {
        let arguments = window - JSBytecode.functionRegister
        try executionState.pointee.frameStack.grow(to: arguments + values.count)
        for index in 0..<values.count { (arguments + index).store(values[index]) }
        return try construct(window, values.count, of: newTarget, frame, pc)
    }

    /// Constructs an object with the constructor of a window, for `newTarget` or for the constructor itself.
    private func construct(
        _ window: UnsafeMutablePointer<JSValue>,
        _ count: Int,
        of newTarget: JSObject?,
        _ frame: JSFramePointer,
        _ pc: UnsafePointer<Int32>
    ) throws -> JSFramePointer {
        if window.isObject {
            if let code = window.knownObject._withUnsafeGuaranteedRef({ $0.enteredCode }),
                code._withUnsafeGuaranteedRef({ $0.entry.isConstructor })
            {
                try charge(2)
                return try enter(code, window, count, of: newTarget, frame, pc)
            }
            if newTarget == nil,
                let direct = window.knownObject._withUnsafeGuaranteedRef({
                    $0.asFunction?.native?.directConstruct
                })
            {
                try charge(2)
                let target = register(1, frame, pc)
                let arguments = UnsafeRawPointer(window - JSBytecode.functionRegister)
                let selfRaw = Unmanaged.passUnretained(self).toOpaque()
                if target.words.pointee.isReferenceFree {
                    if direct(arguments, count, target, selfRaw) {
                        frame.pointee.instruction = pc + callStep(of: pc)
                        return frame
                    }
                } else {
                    var value = JSValueWords(payload: 0, upper: 0, high: 0, tag: JSValueWords.undefinedTag)
                    let ok = withUnsafeMutablePointer(to: &value) { pointer in
                        direct(arguments, count, pointer, selfRaw)
                    }
                    if ok {
                        target.end()
                        target.words.pointee = value
                        frame.pointee.instruction = pc + callStep(of: pc)
                        return frame
                    }
                }
            }
        }
        guard case .object(let object) = window.pointee, JSInterpreter.isConstructor(object) else {
            if newTarget != nil { throw JSError.type("the superclass is not a constructor") }
            let callee = bytecode(of: frame).callee(of: pc)
            throw JSError.type("\(callee.map(JSInterpreter.describe) ?? "value") is not a constructor")
        }
        try charge(2)
        guard let code = try enterableCode(of: object),
            code._withUnsafeGuaranteedRef({ $0.entry.isConstructor })
        else {
            if let native = object.asFunction?.native, case .builtin(constructs: true, _) = native.callee,
                let body = native.body
            {
                try checkStack()
                let arguments = window - JSBytecode.functionRegister
                let buffer = UnsafeBufferPointer(start: UnsafePointer(arguments), count: count)
                defer {
                    for index in 0..<count {
                        let slot = arguments + index
                        if !slot.isPlain { slot.end() }
                    }
                }
                return complete(
                    try body(self, .undefined, buffer, newTarget ?? object),
                    window,
                    frame,
                    pc
                )
            }
            let values = takeWindow(window - JSBytecode.functionRegister, count)
            return complete(try construct(object, values, newTarget: newTarget), window, frame, pc)
        }
        return try enter(code, window, count, of: newTarget, frame, pc)
    }

    private enum ConstructorKeys {
        static let prototype = JSShapeKey.string("prototype")
    }

    /// Enters the constructor in a window. The one of a class that extends no other gets a new object.
    @inline(__always)
    private func enter(
        _ code: Unmanaged<JSBytecode>,
        _ window: UnsafeMutablePointer<JSValue>,
        _ count: Int,
        of newTarget: JSObject?,
        _ frame: JSFramePointer,
        _ pc: UnsafePointer<Int32>
    ) throws -> JSFramePointer {
        try window.knownObject._withUnsafeGuaranteedRef { object in
            let target = newTarget ?? object
            var flags = target === object ? JSFrame.Flags.constructs.union(.isNewTarget) : .constructs
            if code._withUnsafeGuaranteedRef({ $0.entry.isDerived }) {
                flags = flags.union(.isDerived)
                if code._withUnsafeGuaranteedRef({ $0.entry.forwardsArguments }) {
                    return try forward(code, window, count, of: target, flags, frame, pc)
                }
                (window + 1).store(.undefined)
            } else if code._withUnsafeGuaranteedRef({ $0.entry.returnsObject }), target === object,
                object.classElements == nil
            {
                // Nothing can see an object that the function does not return.
                (window + 1).store(.undefined)
                flags = .none
            } else {
                let known = data(
                    of: target,
                    ConstructorKeys.prototype,
                    &executionState.pointee.constructorPrototype
                )
                let instance: JSObject
                if case .object(let prototype)? = known {
                    if let pooled = realm.takeOrdinaryObject(
                        prototype: prototype,
                        shape: realm.shapes.root(.ordinary)
                    ) {
                        realm.add(pooled)
                        instance = pooled
                    } else {
                        instance = makeObject(prototype: prototype)
                    }
                } else {
                    let proto = try prototype(forNew: target, default: objectPrototype)
                    if let pooled = realm.takeOrdinaryObject(
                        prototype: proto,
                        shape: realm.shapes.root(.ordinary)
                    ) {
                        realm.add(pooled)
                        instance = pooled
                    } else {
                        instance = makeObject(prototype: proto)
                    }
                }
                instance.reserveSlots(target.instanceSlots)
                (window + 1).store(.object(instance))
                if object.classElements != nil { try initializeInstance(instance, of: object) }
            }
            let result = register(1, frame, pc)
            if code._withUnsafeGuaranteedRef({ $0.isConstructedPlainly }) {
                let entered = try pushFrame(code, window, count, result: result, flags: flags, steps: 0)
                if let register = code._withUnsafeGuaranteedRef({ $0.entry.newTargetRegister }) {
                    entered.pointee.registers[register] = .object(target)
                }
                return entered
            }
            return try prepareFrame(
                code,
                window,
                count,
                result: result,
                flags: flags,
                steps: 0,
                newTarget: target
            )
        }
    }

    /// Enters the constructor of a class that extends another one and declares none, and then the
    /// superclass with the same arguments.
    @inline(never)
    private func forward(
        _ code: Unmanaged<JSBytecode>,
        _ window: UnsafeMutablePointer<JSValue>,
        _ count: Int,
        of newTarget: JSObject,
        _ flags: JSFrame.Flags,
        _ frame: JSFramePointer,
        _ pc: UnsafePointer<Int32>
    ) throws -> JSFramePointer {
        // Classes that extend each other this way nest here.
        try checkStack()
        let parent = window.knownObject._withUnsafeGuaranteedRef { prototype(of: $0) }
        // The window of the superclass takes the place of the arguments, which move behind it.
        let inner = window - JSBytecode.functionRegister
        let arguments = inner - JSBytecode.functionRegister
        try executionState.pointee.frameStack.grow(to: arguments + count)
        for index in (0..<count).reversed() { (arguments + index).store((inner + index).take()) }
        inner.store(parent.map(JSValue.object) ?? .null)
        (inner + 1).store(.object(newTarget))
        (window + 1).store(.undefined)
        let entered = try pushFrame(
            code,
            window,
            code._withUnsafeGuaranteedRef { $0.parameterCount },
            result: register(1, frame, pc),
            flags: flags,
            steps: 0
        )
        let call = entered.pointee.instruction.unsafelyUnwrapped
        return try construct(inner, count, of: newTarget, entered, call)
    }

    // MARK: Superclasses

    /// What `super()` calls in the constructor of a class, or null.
    private func superConstructor(of constructor: JSObject) -> JSValue {
        prototype(of: constructor).map(JSValue.object) ?? .null
    }

    @inline(never)
    func getSuperConstructor(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let parent =
            if bytecode(of: frame).entry.isDerived {
                (frame.pointee.registers + JSBytecode.functionRegister).knownObject
                    ._withUnsafeGuaranteedRef { superConstructor(of: $0) }
            } else {
                // An arrow function belongs to the constructor around it.
                functionScope(of: frame.pointee.environment)?.function.map(superConstructor)
            }
        register(1, frame, pc).store(parent ?? .null)
    }

    /// Gives a constructor its `this`, from an instruction of the constructor or of an arrow function in it.
    @inline(never)
    func bindThis(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        let isOuter = begin(frame, pc) == .bindOuterThis
        let source = register(1, frame, pc)
        // The arrow functions in a constructor find its `this` in its record.
        let holdsReceiver = bytecode(of: frame).environment?.pointee.holdsReceiver == true
        let record = isOuter || holdsReceiver ? functionScope(of: frame.pointee.environment) : nil
        let this = frame.pointee.registers + JSBytecode.thisRegister
        let value = source.pointee
        let isBound = record.map { $0.thisValue != nil } ?? !this.isPlain
        if isBound { throw JSError.reference("'super' has already been called") }
        record?.thisValue = value
        var constructor = record?.function
        if !isOuter {
            this.store(value)
            source.store(.undefined)
            if case .object(let function) = frame.pointee.registers[JSBytecode.functionRegister] {
                constructor = function
            }
        }
        if case .object(let object) = value, let constructor {
            try initializeInstance(object, of: constructor)
        }
    }
}

extension JSValue {
    /// The syntax of a function that a script defines.
    fileprivate var scriptNode: JSFunctionNode? {
        guard case .object(let object) = self else { return nil }
        return object.asFunction?.node
    }
}

extension JSInterpreter {
    /// The receiver that a function sees. Code that is not strict gets an object.
    @inline(__always)
    func receiver(_ this: JSValue, strict: Bool) throws -> JSValue {
        if strict { return this }
        switch this {
        case .object: return this
        case .undefined, .null: return .object(globalObject)
        default: return .object(try toObject(this))
        }
    }

    /// The bytecode of `node`, or nil when the evaluator has to run it.
    @inline(__always)
    func compiledCode(for node: JSFunctionNode) throws -> JSBytecode? {
        if let code = node.compiled { return code }
        if node.compileFailed { throw JSError.range("native stack nesting is too deep") }
        return node.evaluatorReason == nil ? try compile(node) : nil
    }

    /// Parses the function if it has only been checked, before anything looks at its tree.
    @inline(__always)
    func requireTree(of node: JSFunctionNode) throws {
        guard let function = node.unparsed else { return }
        do {
            try node.parse(function, reusing: &spareParserScopes)
        } catch JSError.range("parser nesting is too deep") {
            let result = withNativeStack(of: 64 * 1024 * 1024) {
                Result { try node.parse(function, reusing: &spareParserScopes) }
            }
            guard let result else { throw JSError.range("parser nesting is too deep") }
            try result.get()
        }
    }

    @inline(never)
    private func compile(_ node: JSFunctionNode) throws -> JSBytecode? {
        try requireTree(of: node)
        do {
            do {
                node.compiled = try JSBytecodeCompiler.compile(
                    node,
                    stackLimit: executionState.pointee.stackLimit
                )
            } catch JSBytecodeCompiler.Failure.stackExhausted {
                node.compiled = try compileWithLargeStack(node)
            }
        } catch JSBytecodeCompiler.Failure.unsupported(let reason) {
            node.evaluatorReason = reason
        } catch {
            node.compileFailed = true
            throw JSError.range("native stack nesting is too deep")
        }
        return node.compiled
    }

    /// Compiles a function whose nesting needs more room than the stack of this thread has left. The code
    /// itself needs none, because its values are in registers.
    private func compileWithLargeStack(_ node: JSFunctionNode) throws -> JSBytecode {
        // The parser accepts less nesting than this has room for on any thread that runs scripts. The
        // system provides only the pages in use.
        let size = 64 * 1024 * 1024
        let result = withNativeStack(of: size) {
            Result { try JSBytecodeCompiler.compile(node, stackLimit: NativeStackLimit()) }
        }
        guard let result else { throw JSBytecodeCompiler.Failure.stackExhausted }
        return try result.get()
    }
}
