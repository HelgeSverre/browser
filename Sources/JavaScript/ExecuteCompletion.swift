/// How an error leaves instructions and where they go on.
///
/// The functions that carry out instructions have no handler of their own, because one made every
/// instruction slower. An error reaches the general function of its instruction instead, which looks
/// through the functions that `execute` runs, innermost first, for a `catch`, a `finally` or an iteration
/// to close. It ends the functions above the one that has it and goes on there. Without one, all of
/// them have ended, and `execute` throws the error to the code that started it.
///
/// An error that a script cannot observe, such as a budget that has run out, runs none of them.
extension JSInterpreter {
    /// An error that waits for the end of the `finally` block it has entered.
    struct PendingError {
        let frame: JSFramePointer
        /// The registers of the block, as the operand of its `endFinally`.
        let register: Int32
        /// Nil for a value that a script has thrown, which is in the second register.
        let failure: (any Error)?
        /// The frames of the error, which the block replaces with those of its own statements.
        let unwinding: JSTrace?

        /// The same error for the next frame of a function that has been stopped.
        func moved(to frame: JSFramePointer) -> PendingError {
            PendingError(frame: frame, register: register, failure: failure, unwinding: unwinding)
        }
    }

    /// The `throw` statement. Returns the function that handles the value, ready to go on. Without
    /// one, the functions that `execute` runs have ended, and it has the error to throw.
    @inline(never)
    func raise(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) -> JSFramePointer? {
        _ = begin(frame, pc)
        return raise(register(1, frame, pc).pointee)
    }

    /// The same for a value that arrives at the instruction where the innermost function has stopped.
    func raise(_ value: JSValue) -> JSFramePointer? {
        snapshotUnwinding()
        return handlerFrame(for: nil, thrown: value)
    }

    /// The same for an error of the instruction at `pc`, which `frame` was running.
    @inline(never)
    func recover(from error: any Error, _ frame: JSFramePointer, _ pc: UnsafePointer<Int32>)
        -> JSFramePointer?
    {
        let state = executionState
        if state.pointee.frame == frame {
            frame.pointee.instruction = pc
        } else if let entered = state.pointee.frame {
            // The instruction has entered a function, which has run none of its own. So none of its
            // handlers applies.
            entered.pointee.flags = entered.pointee.flags.union(.ignoresHandlers)
        }
        snapshotUnwinding()
        return handlerFrame(for: error, thrown: nil)
    }

    /// The function with the innermost handler for an error or a thrown value, ready to go on there. The
    /// functions above it have ended. An async function without one rejects its promise, and its caller
    /// goes on. Nil if all functions that `execute` runs have ended, with the error in `failure` unless
    /// the last one was such an async function.
    private func handlerFrame(for error: (any Error)?, thrown value: JSValue?) -> JSFramePointer? {
        let state = executionState
        // The value of an error is made when the first handler needs it, and once.
        var thrown = value
        while let frame = state.pointee.frame {
            let code = bytecode(of: frame)
            // The code that started `execute` gets what its function does not handle.
            let isLast = frame.pointee.flags.contains(.isEntry)
            if code.handlers.count > 0, !frame.pointee.flags.contains(.ignoresHandlers),
                let instruction = frame.pointee.instruction
            {
                let word = Int32(truncatingIfNeeded: instruction - UnsafePointer(code.words))
                for index in 0..<code.handlers.count {
                    let handler = code.handlers.start[index]
                    guard handler.start <= word, word < handler.end else { continue }
                    if thrown == nil, let error { thrown = catchValue(for: error) }
                    // No handler runs for an error that a script cannot observe.
                    guard let thrown else { return abandon(frame, error) }
                    // The error can have left an expression that is stricter than the function.
                    state.pointee.strict = code.strict
                    // A call that failed can have left arguments above the registers.
                    let end = frame.pointee.registers + code.registerCount
                    let top = state.pointee.frameStack.top
                    if top > end {
                        clear(end, count: top - end)
                        state.pointee.frameStack.top = end
                    }
                    let register = (UnsafeMutableRawPointer(frame.pointee.registers) + Int(handler.register))
                        .assumingMemoryBound(to: JSValue.self)
                    switch handler.kind {
                    case .close:
                        // A `return` method of a script runs statements, which would leave their own
                        // frames in place of those of the error.
                        let unwinding = state.pointee.hasSourceStack ? sourceStack?.unwinding : nil
                        do {
                            try closeIteration(register, afterThrow: true)
                        } catch let failure {
                            // Only an error that no script observes leaves the attempt.
                            return abandon(frame, failure)
                        }
                        if state.pointee.hasSourceStack { sourceStack?.unwinding = unwinding }
                        continue
                    case .catch: register.store(thrown)
                    case .finally:
                        register.store(.number(JSExceptionHandler.thrownCompletion))
                        (register + 1).store(thrown)
                        hold(error, frame, handler.register)
                    }
                    leaveScopes(frame, downTo: handler.scopeDepth)
                    frame.pointee.instruction = UnsafePointer(code.words) + Int(handler.target)
                    return frame
                }
            }
            if code.isAsync {
                if thrown == nil, let error { thrown = catchValue(for: error) }
                guard let thrown else { return abandon(frame, error) }
                do { return try reject(frame, thrown) } catch let failure {
                    return abandon(frame, failure)
                }
            }
            let isCoroutine = frame.pointee.flags.contains(.isCoroutine)
            if isCoroutine, code.entry.isAsyncGenerator {
                if thrown == nil, let error { thrown = catchValue(for: error) }
                guard let thrown else { return abandon(frame, error) }
                do { try rejectRequest(frame, thrown) } catch let failure {
                    return abandon(frame, failure)
                }
                return nil
            }
            unwind(to: frame.pointee.caller)
            if isLast { break }
            // An iteration whose generator has failed has ended, and nothing closes it.
            if isCoroutine, let caller = state.pointee.frame { endIteration(of: caller) }
        }
        state.pointee.failure = error ?? value.map(JSThrow.init)
        return nil
    }

    /// Ends the functions that `execute` runs, from `frame` down.
    private func abandon(_ frame: JSFramePointer, _ error: (any Error)?) -> JSFramePointer? {
        executionState.pointee.failure = error
        var last = frame
        while !last.pointee.flags.contains(.isEntry), let caller = last.pointee.caller { last = caller }
        unwind(to: last.pointee.caller)
        return nil
    }

    /// Keeps an error for the `endFinally` of the block that it enters.
    private func hold(_ error: (any Error)?, _ frame: JSFramePointer, _ register: Int32) {
        // The functions above this one have ended. What is left is in the order of the frames, so the
        // entries of this function are the last ones.
        while let last = pendingErrors.last, last.frame > frame { pendingErrors.removeLast() }
        // An earlier run of the block has ended too, whichever blocks an error has entered since. A
        // jump out of a block leaves its entry behind, so there is at most one for each block.
        var index = pendingErrors.count
        while index > 0, pendingErrors[index - 1].frame == frame {
            index -= 1
            guard pendingErrors[index].register == register else { continue }
            pendingErrors.remove(at: index)
            break
        }
        pendingErrors.append(
            PendingError(
                frame: frame,
                register: register,
                failure: error.flatMap { type(of: $0) == JSThrow.self ? nil : $0 },
                unwinding: sourceStack?.unwinding
            )
        )
    }

    /// The end of a `finally` block that an error has entered: throws the error again. The host then
    /// gets the error that it would have got without the block, with its type.
    @inline(never)
    func endFinally(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let registers = register(1, frame, pc)
        guard case .number(JSExceptionHandler.thrownCompletion) = registers.pointee else { return }
        let value = (registers + 1).take()
        // A block that code has left in another way since has left its error behind.
        let held = pendingErrors.lastIndex { $0.frame == frame && $0.register == pc[1] }
        guard let held else { throw JSThrow(value: value) }
        let pending = pendingErrors[held]
        pendingErrors.removeSubrange(held...)
        if executionState.pointee.hasSourceStack { sourceStack?.unwinding = pending.unwinding }
        throw pending.failure ?? JSThrow(value: value)
    }

    // MARK: Resources

    @inline(never)
    func getDisposer(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let resource = register(1, frame, pc)
        let value = resource.pointee
        let method =
            JSInterpreter.isNullish(value) ? .undefined : try disposalMethod(of: value, isAsync: false).0
        (resource + 1).store(method)
    }

    @inline(never)
    func dispose(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let completion = register(1, frame, pc)
        let window = register(2, frame, pc)
        for index in stride(from: Int(pc[3]) - 2, through: 0, by: -2) {
            let value = (window + index).take()
            let method = (window + index + 1).take()
            if case .undefined = method { continue }
            do {
                _ = try call(method, this: value, [])
            } catch {
                // No other method runs for an error that a script cannot observe.
                guard let thrown = catchValue(for: error) else { throw error }
                snapshotUnwinding()
                add(thrown, error, to: completion, frame, pc[1])
            }
        }
    }

    /// Makes an error of a disposal the way in which the `finally` block of the resources was entered,
    /// together with an earlier error. `word` is the operand of the registers in `completion`.
    private func add(
        _ thrown: JSValue,
        _ error: (any Error)?,
        to completion: UnsafeMutablePointer<JSValue>,
        _ frame: JSFramePointer,
        _ word: Int32
    ) {
        if case .number(JSExceptionHandler.thrownCompletion) = completion.pointee {
            (completion + 1).store(.object(makeSuppressedError(thrown, completion[1])))
            hold(nil, frame, word)
        } else {
            completion.store(.number(JSExceptionHandler.thrownCompletion))
            (completion + 1).store(thrown)
            hold(error, frame, word)
        }
    }

    @inline(never)
    func disposalFailed(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) {
        _ = begin(frame, pc)
        add(register(2, frame, pc).pointee, nil, to: register(1, frame, pc), frame, pc[1])
    }

    @inline(never)
    func getAsyncDisposer(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let resource = register(1, frame, pc)
        let value = resource.pointee
        let isAsync = pc[3] != 0
        if JSInterpreter.isNullish(value) {
            // Without a method there still is something to wait for.
            if isAsync { (resource + 2).store(.boolean(true)) }
            return
        }
        let (method, kind) = try disposalMethod(of: value, isAsync: isAsync)
        if kind == .asyncFromSync {
            let disposal = JSSynchronousDisposal(value: value, method: method)
            let wrapper = makeBuiltin("", 0, capturing: disposal) { disposal, interpreter, _ in
                .object(try interpreter.promise(of: disposal))
            }
            (resource + 1).store(.object(wrapper))
        } else {
            (resource + 1).store(method)
        }
        (resource + 2).store(.boolean(isAsync))
    }

    /// The promise that settles with what a method does which returns nothing to wait for.
    private func promise(of disposal: JSSynchronousDisposal) throws -> JSObject {
        let promise = makePromise()
        do {
            _ = try call(disposal.method, this: disposal.value, [])
            try fulfillPromise(promise, value: .undefined)
        } catch {
            guard let reason = catchValue(for: error) else { throw error }
            try rejectPromise(promise, reason: reason)
        }
        return promise
    }

    /// Returns false when all resources are disposed of.
    @inline(never)
    func disposeNext(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws -> Bool {
        _ = begin(frame, pc)
        let result = register(1, frame, pc)
        let completion = register(2, frame, pc)
        let needsWait = register(3, frame, pc)
        let hasWaited = needsWait + 1
        func isWaitDue() -> Bool {
            guard case .boolean(true) = needsWait.pointee, case .boolean(false) = hasWaited.pointee else {
                return false
            }
            needsWait.store(.boolean(false))
            result.store(.undefined)
            return true
        }
        for index in stride(from: Int(pc[4]) - 3, to: 0, by: -3) {
            let resource = needsWait + index
            guard case .boolean(let isAsync) = resource[2] else { continue }
            if !isAsync, isWaitDue() { return true }
            (resource + 2).store(.undefined)
            let value = resource.take()
            let method = (resource + 1).take()
            if case .undefined = method {
                if isAsync { needsWait.store(.boolean(true)) }
                continue
            }
            do {
                let answer = try call(method, this: value, [])
                guard isAsync else { continue }
                hasWaited.store(.boolean(true))
                result.store(answer)
                return true
            } catch {
                // No other method runs for an error that a script cannot observe.
                guard let thrown = catchValue(for: error) else { throw error }
                snapshotUnwinding()
                add(thrown, error, to: completion, frame, pc[2])
            }
        }
        return isWaitDue()
    }
}

/// A resource of `await using` that only has a method which returns nothing to wait for.
private final class JSSynchronousDisposal: JSReferenceHolder {
    let value: JSValue
    let method: JSValue

    init(value: JSValue, method: JSValue) {
        self.value = value
        self.method = method
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(value)
        graph.visit(method)
    }
}
