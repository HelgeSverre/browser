import Darwin

/// Thread-local free list for coroutine register buffers larger than `JSSlotBuffer.largestKeptClass`
/// so recursive generators reuse allocations instead of hitting malloc/free on every call.
/// Also holds the reusable delegate chain stack for synchronous `yield*` forwarding.
private final class JSCoroutineBufferPool {
    private struct Entry {
        var pointer: UnsafeMutablePointer<JSValue>
        var slotClass: UInt8
    }

    private static let maxEntries = 16
    private static let maxCoroutines = 16
    private static let key: pthread_key_t = {
        var key = pthread_key_t()
        pthread_key_create(&key) { raw in
            Unmanaged<JSCoroutineBufferPool>.fromOpaque(raw).release()
        }
        return key
    }()

    private let entries: UnsafeMutablePointer<Entry>
    private var entryCount = 0
    /// Reusable stack of delegating `yield*` parents for the active `run` trampoline.
    private var chainStorage: UnsafeMutablePointer<Unmanaged<JSCoroutine>>
    private var chainCapacity = 16
    var delegateChainCount = 0
    /// Free list of completed synchronous `JSCoroutine` shells for reuse by inline `yield*`.
    private var freeCoroutines: [JSCoroutine] = []
    /// The top-level frame currently running a `.resume` microtask job from `settle`, or nil.
    var microtaskEntryFrame: JSFramePointer?

    init() {
        entries = .allocate(capacity: Self.maxEntries)
        chainStorage = .allocate(capacity: 16)
        freeCoroutines.reserveCapacity(Self.maxCoroutines)
    }

    @inline(__always)
    func popCoroutine() -> JSCoroutine? {
        freeCoroutines.popLast()
    }

    @inline(__always)
    func pushCoroutine(_ coroutine: JSCoroutine) {
        guard freeCoroutines.count < Self.maxCoroutines else { return }
        freeCoroutines.append(coroutine)
    }

    deinit {
        for index in 0..<entryCount {
            JSSlotBuffer.free(entries[index].pointer, entries[index].slotClass)
        }
        entries.deallocate()
        chainStorage.deallocate()
    }

    @inline(__always)
    func pushDelegate(_ coroutine: Unmanaged<JSCoroutine>) {
        if delegateChainCount == chainCapacity { growChain() }
        chainStorage[delegateChainCount] = coroutine
        delegateChainCount &+= 1
    }

    @inline(__always)
    func popDelegate() -> Unmanaged<JSCoroutine> {
        delegateChainCount &-= 1
        return chainStorage[delegateChainCount]
    }

    @inline(never)
    private func growChain() {
        let nextCapacity = chainCapacity &* 2
        let next = UnsafeMutablePointer<Unmanaged<JSCoroutine>>.allocate(capacity: nextCapacity)
        next.initialize(from: chainStorage, count: delegateChainCount)
        chainStorage.deallocate()
        chainStorage = next
        chainCapacity = nextCapacity
    }

    @inline(__always)
    static func current() -> JSCoroutineBufferPool {
        if let raw = pthread_getspecific(key) {
            return Unmanaged<JSCoroutineBufferPool>.fromOpaque(raw).takeUnretainedValue()
        }
        let pool = JSCoroutineBufferPool()
        pthread_setspecific(key, Unmanaged.passRetained(pool).toOpaque())
        return pool
    }

    @inline(__always)
    static func allocate(_ slotClass: UInt8) -> UnsafeMutablePointer<JSValue> {
        if slotClass > JSSlotBuffer.largestKeptClass {
            let pool = current()
            var index = pool.entryCount
            while index > 0 {
                index -= 1
                if pool.entries[index].slotClass == slotClass {
                    let pointer = pool.entries[index].pointer
                    pool.entryCount -= 1
                    if index != pool.entryCount {
                        pool.entries[index] = pool.entries[pool.entryCount]
                    }
                    return pointer
                }
            }
        }
        return JSSlotBuffer.allocate(slotClass)
    }

    @inline(__always)
    static func free(_ pointer: UnsafeMutablePointer<JSValue>, _ slotClass: UInt8) {
        if slotClass > JSSlotBuffer.largestKeptClass {
            let pool = current()
            if pool.entryCount < maxEntries {
                pool.entries[pool.entryCount] = Entry(pointer: pointer, slotClass: slotClass)
                pool.entryCount += 1
                return
            }
        }
        JSSlotBuffer.free(pointer, slotClass)
    }
}

/// A function that has stopped in the middle of its code and can go on: the body of a generator, or an
/// async function at an `await`.
///
/// While the function is stopped, this has everything that its frame had, and nothing else refers to the
/// values. While it runs, the frame has them, and this is empty apart from the memory for the registers.
/// Moving them is a copy of plain memory in both directions, so it counts no references.
///
/// The registers go back to the stack to run. All instructions then find them as they do in any other
/// function, and the windows of calls follow them.
final class JSCoroutine {
    enum State: UInt8 {
        /// The parameters have their values, and no statement has run.
        case start
        /// The function has stopped at a `yield`.
        case yielded
        /// The function waits for a promise. A job or a reaction of the promise holds the coroutine.
        case awaiting
        case running
        /// An async generator has ended and settles what is left of its requests. A job or a reaction of a
        /// promise holds the coroutine, or the code that settles them.
        case draining
        /// The function has returned or failed, or has ended without having run.
        case completed
    }

    /// What a coroutine hands to the code that has resumed it.
    enum Outcome: UInt8 {
        /// The operand of a `yield`.
        case value
        /// The result object of the iterator that a `yield*` delegates to.
        case result
        /// What the function has returned.
        case returned
    }

    fileprivate(set) var state = State.start
    /// How the function goes on at a `yield*`.
    fileprivate(set) var operation = JSIteratorOperation.next
    /// `ExecutionState.strict` where the function has stopped.
    fileprivate var strict = false
    fileprivate var slotClass: UInt8
    fileprivate var registerCount: Int
    fileprivate var scopeDepth: Int32 = 0
    /// The function in the first register keeps the code.
    fileprivate var code: Unmanaged<JSBytecode>
    /// Unretained pointer to the active synchronous generator delegated to via `yield*`.
    /// Valid only while `state == .yielded`, during which `registers` or `ownedDelegate` strongly retains it.
    fileprivate var delegate: Unmanaged<JSCoroutine>?
    /// Strongly-owned child coroutine for an inline `yield*` that has not needed a generator JSObject.
    fileprivate var ownedDelegate: JSCoroutine?
    /// Captured `function.prototype` for lazy JSObject materialization if `.return()`/`.throw()` arrives.
    fileprivate var generatorPrototype: JSObject?
    fileprivate var instruction: UnsafePointer<Int32>
    /// The innermost environment record. Holds a reference while `scopeDepth` is not zero.
    fileprivate var scope: UnsafeMutableRawPointer
    /// The registers of the function, from `JSBytecode.functionRegister` on. The first `count` have a value.
    /// Released back to the buffer pool once the coroutine completes.
    fileprivate var registers: UnsafeMutablePointer<JSValue>?
    fileprivate var count = 0
    /// The errors that wait for the end of the `finally` blocks that the function is in.
    fileprivate var pendingErrors: [JSInterpreter.PendingError] = []
    /// What the call of an async function has returned.
    fileprivate var promise: JSObject?
    /// What an async generator still has to answer. Nil for any other function.
    fileprivate let requests: JSGeneratorRequests?

    fileprivate init(_ frame: JSFramePointer) {
        code = frame.pointee.code
        scope = frame.pointee.scope
        instruction = frame.pointee.instruction.unsafelyUnwrapped
        let (totalRegisters, isAsyncGenerator) = code._withUnsafeGuaranteedRef {
            ($0.registerCount, $0.entry.isAsyncGenerator)
        }
        registerCount = totalRegisters
        let capacity = totalRegisters - JSBytecode.functionRegister
        slotClass = JSSlotBuffer.sizeClass(for: capacity)
        registers = JSCoroutineBufferPool.allocate(slotClass)
        requests = isAsyncGenerator ? JSGeneratorRequests() : nil
    }

    @inline(__always)
    fileprivate static func takeSync(_ frame: JSFramePointer, prototype: JSObject? = nil) -> JSCoroutine {
        let pool = JSCoroutineBufferPool.current()
        if let reused = pool.popCoroutine() {
            reused.reinitSync(frame, prototype: prototype)
            return reused
        }
        let created = JSCoroutine(frame)
        created.generatorPrototype = prototype
        return created
    }

    @inline(__always)
    private func reinitSync(_ frame: JSFramePointer, prototype: JSObject?) {
        assert(requests == nil && count == 0 && registers == nil && ownedDelegate == nil)
        state = .start
        operation = .next
        strict = false
        scopeDepth = 0
        code = frame.pointee.code
        delegate = nil
        generatorPrototype = prototype
        instruction = frame.pointee.instruction.unsafelyUnwrapped
        scope = frame.pointee.scope
        let totalRegisters = code._withUnsafeGuaranteedRef { $0.registerCount }
        registerCount = totalRegisters
        let capacity = totalRegisters - JSBytecode.functionRegister
        slotClass = JSSlotBuffer.sizeClass(for: capacity)
        registers = JSCoroutineBufferPool.allocate(slotClass)
        promise = nil
    }

    var isAsyncGenerator: Bool { requests != nil }
    var hasDelegate: Bool { delegate != nil }

    deinit {
        if count > 0 { releaseContents() }
        if let registers { JSCoroutineBufferPool.free(registers, slotClass) }
    }

    /// Returns the register buffer to the pool once no frame or live value uses it.
    fileprivate func releaseRegisters() {
        guard count == 0, let buffer = registers else { return }
        registers = nil
        JSCoroutineBufferPool.free(buffer, slotClass)
    }

    /// Ends a function that is stopped.
    fileprivate func complete() {
        state = .completed
        delegate = nil
        ownedDelegate = nil
        generatorPrototype = nil
        if count > 0 { releaseContents() }
        releaseRegisters()
    }

    /// Releases what a stopped function holds, without nesting for values that hold others.
    private func releaseContents() {
        delegate = nil
        ownedDelegate = nil
        generatorPrototype = nil
        guard let registers else {
            count = 0
            return
        }
        let heap = JSThreadHeap.current
        let held = count
        count = 0
        for index in 0..<held { heap.takeObject(from: &registers[index]) }
        registers.deinitialize(count: held)
        if scopeDepth > 0 {
            scopeDepth = 0
            heap.discard(Unmanaged<JSScope>.fromOpaque(scope))
        }
        pendingErrors = []
        heap.drain()
    }
}

extension JSCoroutine: JSReferenceHolder {
    func visitReferences(_ graph: inout JSReferenceGraph) {
        if let registers {
            for index in 0..<count { graph.visit(registers[index]) }
        }
        if scopeDepth > 0 { graph.visit(JSScope.record(of: scope)) }
        graph.visit(record: ownedDelegate)
        graph.visit(generatorPrototype)
        graph.visit(promise)
        requests?.visitReferences(&graph)
    }
}

/// The calls of `next`, `return` and `throw` that an async generator has not answered yet, the oldest one
/// first. While the generator runs, that is the one it runs for.
final class JSGeneratorRequests {
    struct Request {
        let operation: JSIteratorOperation
        let value: JSValue
        let promise: JSObject
    }

    private var inlineFirst: Request?
    private var tail: [Request?] = []
    private var head = 0

    var first: Request? { inlineFirst }
    var count: Int { (inlineFirst == nil ? 0 : 1) + (tail.count - head) }

    func append(_ request: Request) {
        if inlineFirst == nil {
            inlineFirst = request
        } else {
            tail.append(request)
        }
    }

    func removeFirst() -> Request? {
        guard let request = inlineFirst else { return nil }
        if head < tail.count {
            inlineFirst = tail[head]
            tail[head] = nil
            head += 1
            // The places in front of the head are given up when they are as many as those behind it.
            if head * 2 >= tail.count {
                tail.removeFirst(head)
                head = 0
            }
        } else {
            inlineFirst = nil
        }
        return request
    }

    func removeFirstPromise() -> JSObject? {
        guard let request = inlineFirst else { return nil }
        if head < tail.count {
            inlineFirst = tail[head]
            tail[head] = nil
            head += 1
            if head * 2 >= tail.count {
                tail.removeFirst(head)
                head = 0
            }
        } else {
            inlineFirst = nil
        }
        return request.promise
    }

    func removeAll() {
        inlineFirst = nil
        if !tail.isEmpty {
            tail = []
            head = 0
        }
    }

    fileprivate func visitReferences(_ graph: inout JSReferenceGraph) {
        if let first = inlineFirst {
            graph.visit(first.value)
            graph.visit(first.promise)
        }
        if !tail.isEmpty {
            tail.claimStorage()
            for case let request? in tail {
                graph.visit(request.value)
                graph.visit(request.promise)
            }
        }
    }
}

extension JSFrame.Flags {
    /// The frame belongs to a coroutine, which it holds.
    static let isCoroutine = JSFrame.Flags(rawValue: 32)
    /// A `return` that has reached a `yield*` has resumed the generator. When it returns, so does the
    /// generator that delegates to it.
    static let isReturning = JSFrame.Flags(rawValue: 64)
    /// A synchronous generator entered directly from a `yield*` call site without allocating a JSObject.
    static let isInlineYieldStar = JSFrame.Flags(rawValue: 512)
}

extension JSInterpreter {
    // MARK: Stopping

    /// Moves `count` raw `JSValue` registers without ARC between disjoint stack and coroutine buffers.
    @inline(__always)
    private func copyRegisters(
        from source: UnsafePointer<JSValue>,
        to destination: UnsafeMutablePointer<JSValue>,
        count: Int
    ) {
        if count <= 8 {
            var index = 0
            while index < count {
                (destination + index).words.pointee = (source + index).words.pointee
                index &+= 1
            }
        } else {
            UnsafeMutableRawPointer(destination).copyMemory(
                from: source,
                byteCount: count &* MemoryLayout<JSValue>.stride
            )
        }
    }

    /// Moves everything that a frame has to a coroutine and ends the frame. The function goes on at `pc`.
    /// Its registers from `live` on are temporaries that nothing reads again.
    ///
    /// The frame gives up its reference to the coroutine, so the caller of this has to keep it.
    /// Saves a frame into `coroutine` and pops it. Returns the coroutine reference that the frame owned
    /// so the caller can release it after leaving any `_withUnsafeGuaranteedRef` scope.
    @inline(__always)
    private func suspend(
        _ frame: JSFramePointer,
        to coroutine: JSCoroutine,
        _ state: JSCoroutine.State,
        live: Int,
        at pc: UnsafePointer<Int32>
    ) -> Unmanaged<JSCoroutine>? {
        let start = frame.pointee.registers + JSBytecode.functionRegister
        let count = live - JSBytecode.functionRegister
        let end = frame.pointee.registers + coroutine.registerCount
        var register = start + count
        while register < end {
            if !register.isPlain { register.clear() }
            register += 1
        }
        if count > 0 {
            copyRegisters(from: start, to: coroutine.registers.unsafelyUnwrapped, count: count)
        }
        // The function was entered with the registers of its caller, which stay in use.
        let top = frame.pointee.callerTop.unsafelyUnwrapped
        register = start
        while register < top, register < start + count {
            register.setUndefined()
            register += 1
        }
        coroutine.count = count
        coroutine.instruction = pc
        coroutine.scope = frame.pointee.scope
        coroutine.scopeDepth = frame.pointee.scopeDepth
        let execution = executionState
        coroutine.strict = execution.pointee.strict
        if frame.pointee.scopeDepth > 0, !frame.pointee.environment.registeredInRealm {
            registerScope(frame.pointee.environment)
        }
        if !pendingErrors.isEmpty { takePendingErrors(of: frame, coroutine) }
        coroutine.state = state
        let owned: Unmanaged<JSCoroutine>?
        if frame.pointee.flags.contains(.isCoroutine) {
            frame.pointee.flags = JSFrame.Flags(
                rawValue: frame.pointee.flags.rawValue & ~JSFrame.Flags.isCoroutine.rawValue
            )
            owned = frame.pointee.coroutine
        } else {
            owned = nil
        }
        execution.pointee.frameStack.top = top
        execution.pointee.callDepth = execution.pointee.callDepth &- 1
        execution.pointee.strict = frame.pointee.callerIsStrict
        execution.pointee.frame = frame.pointee.caller
        execution.pointee.frameStack.pop(frame)
        return owned
    }

    @inline(never)
    private func takePendingErrors(of frame: JSFramePointer, _ coroutine: JSCoroutine) {
        while let last = pendingErrors.last, last.frame >= frame {
            if last.frame == frame { coroutine.pendingErrors.insert(last, at: 0) }
            pendingErrors.removeLast()
        }
    }

    @inline(never)
    private func restorePendingErrors(of frame: JSFramePointer, _ coroutine: JSCoroutine) {
        while let last = pendingErrors.last, last.frame >= frame { pendingErrors.removeLast() }
        for error in coroutine.pendingErrors { pendingErrors.append(error.moved(to: frame)) }
        coroutine.pendingErrors = []
    }

    /// Ends the coroutine of a frame that ends.
    @inline(__always)
    func completeCoroutine(of frame: JSFramePointer) {
        guard frame.pointee.flags.contains(.isCoroutine) else { return }
        frame.pointee.flags = JSFrame.Flags(
            rawValue: frame.pointee.flags.rawValue & ~JSFrame.Flags.isCoroutine.rawValue
        )
        var recycle = false
        frame.pointee.coroutine._withUnsafeGuaranteedRef {
            if $0.state != .draining {
                $0.state = .completed
                $0.ownedDelegate = nil
                $0.generatorPrototype = nil
                $0.releaseRegisters()
                if $0.requests == nil, $0.count == 0, $0.registers == nil, $0.pendingErrors.isEmpty {
                    $0.promise = nil
                    recycle = true
                }
            }
        }
        if recycle, frame.pointee.coroutine.isOnlyReference {
            let finished = frame.pointee.coroutine.takeRetainedValue()
            JSCoroutineBufferPool.current().pushCoroutine(finished)
            return
        }
        frame.pointee.coroutine.release()
    }

    // MARK: Going on

    /// Makes a stopped function the innermost one. It goes on with `value`: after a `yield` for `next`, at
    /// the way out behind it for `return`, and at the `yield` itself for `throw`, where the caller has to
    /// raise the value. A `yield*` always runs again, with the operation.
    @inline(__always)
    private func enter(
        _ coroutine: JSCoroutine,
        _ operation: JSIteratorOperation,
        _ value: JSValue,
        result: UnsafeMutablePointer<JSValue>,
        flags: JSFrame.Flags,
        afterYieldStar: Bool = false,
        throwingAtYieldStar: Bool = false
    ) throws -> JSFramePointer {
        let state = executionState
        let depth = state.pointee.callDepth
        guard depth < limits.maximumCallDepth else { throw JSError.range("maximumCallDepth reached") }
        let start = state.pointee.frameStack.top
        let registers = start - JSBytecode.functionRegister
        let registerCount = coroutine.registerCount
        let end = registers + registerCount
        try state.pointee.frameStack.reach(end)
        let frame = try state.pointee.frameStack.push()
        if coroutine.count > 0 {
            copyRegisters(from: coroutine.registers.unsafelyUnwrapped, to: start, count: coroutine.count)
        }
        var register = start + coroutine.count
        while register < end {
            register.setUndefined()
            register += 1
        }
        coroutine.count = 0
        coroutine.delegate = nil
        state.pointee.frameStack.top = end
        frame.start(
            coroutine.code,
            at: coroutine.instruction,
            registers: registers,
            scope: coroutine.scope,
            flags: flags.union(.isCoroutine),
            callerIsStrict: state.pointee.strict,
            callerTop: start,
            result: result,
            caller: state.pointee.frame,
            sourceDepth: state.pointee.sourceDepth
        )
        frame.pointee.scopeDepth = coroutine.scopeDepth
        coroutine.scopeDepth = 0
        frame.pointee.coroutine = .passRetained(coroutine)
        state.pointee.callDepth = depth &+ 1
        state.pointee.strict = coroutine.strict
        state.pointee.frame = frame
        if !coroutine.pendingErrors.isEmpty { restorePendingErrors(of: frame, coroutine) }
        let isStarted = coroutine.state != .start
        coroutine.state = .running
        guard isStarted else { return frame }
        let pc = coroutine.instruction
        if throwingAtYieldStar {
            coroutine.operation = .next
            return frame
        }
        // The register had the value that has left the function, so it holds none.
        self.register(1, frame, pc).store(value)
        let opcode = UInt8(truncatingIfNeeded: pc.pointee)
        if afterYieldStar {
            frame.pointee.instruction = pc + Int(pc[4])
        } else if opcode == JSOpcode.yieldStar.rawValue {
            coroutine.operation = operation
        } else if operation != .throw {
            let length = opcode == JSOpcode.await.rawValue ? JSBytecode.awaitLength : Int(pc[3])
            frame.pointee.instruction = pc + (operation == .next ? length : JSBytecode.yieldLength)
        }
        return frame
    }

    /// The generator that `next` of an iteration resumes, if that is all it does.
    @inline(__always)
    func resumable(_ iterator: JSObject, _ next: UnsafeMutablePointer<JSValue>) -> JSCoroutine? {
        guard next.isObject else { return nil }
        return next.knownObject._withUnsafeGuaranteedRef { resumable(iterator, $0) }
    }

    /// The same for the two registers of an iteration.
    @inline(__always)
    func resumable(_ iteration: UnsafeMutablePointer<JSValue>) -> JSCoroutine? {
        guard iteration.isObject, (iteration + 1).isObject else { return nil }
        return iteration.knownObject._withUnsafeGuaranteedRef { resumable($0, iteration + 1) }
    }

    @inline(__always)
    func resumable(_ iterator: JSObject, _ next: JSObject) -> JSCoroutine? {
        guard next.asFunction?.forwarding == .resume, case .coroutine(let coroutine) = iterator.builtinSlots,
            iterator.realm === realm, coroutine.state == .start || coroutine.state == .yielded,
            !coroutine.isAsyncGenerator
        else { return nil }
        return coroutine
    }

    @inline(__always)
    private func resumableUnretained(
        _ iterator: JSObject,
        _ next: UnsafeMutablePointer<JSValue>
    ) -> Unmanaged<JSCoroutine>? {
        guard next.isObject else { return nil }
        return next.knownObject._withUnsafeGuaranteedRef { nextObject in
            guard nextObject.asFunction?.forwarding == .resume,
                case .coroutine(let coroutine) = iterator.builtinSlots,
                iterator.realm === realm,
                coroutine.state == .start || coroutine.state == .yielded,
                !coroutine.isAsyncGenerator
            else { return nil }
            return .passUnretained(coroutine)
        }
    }

    /// The same for the two registers of an iteration, without retaining the coroutine.
    @inline(__always)
    func resumableUnretained(_ iteration: UnsafeMutablePointer<JSValue>) -> Unmanaged<JSCoroutine>? {
        guard iteration.isObject, (iteration + 1).isObject else { return nil }
        guard (iteration + 1).knownObject._withUnsafeGuaranteedRef({ $0.asFunction?.forwarding == .resume })
        else { return nil }
        return iteration.knownObject._withUnsafeGuaranteedRef { iterator in
            guard case .coroutine(let coroutine) = iterator.builtinSlots,
                iterator.realm === realm,
                coroutine.state == .start || coroutine.state == .yielded,
                !coroutine.isAsyncGenerator
            else { return nil }
            return .passUnretained(coroutine)
        }
    }

    /// Resumes a non-delegating synchronous generator with `undefined` for `iteratorNext`, avoiding
    /// redundant delegation checks and coroutine retain/release churn in the caller.
    @inline(never)
    func enterSimpleGenerator(
        _ coroutineRef: Unmanaged<JSCoroutine>,
        result: UnsafeMutablePointer<JSValue>
    ) throws -> JSFramePointer {
        try coroutineRef._withUnsafeGuaranteedRef { coroutine in
            try enter(coroutine, .next, .undefined, result: result, flags: .none)
        }
    }

    /// Resumes a generator for the instruction that runs, which gets what the generator hands over
    /// when `deliver` reaches it.
    @inline(never)
    func enter(
        _ coroutine: JSCoroutine,
        _ value: JSValue,
        result: UnsafeMutablePointer<JSValue>
    ) throws -> JSFramePointer {
        if coroutine.state == .yielded, !coroutine.isAsyncGenerator,
            coroutine.operation == .next, coroutine.delegate != nil
        {
            return try enterDelegated(coroutine, value, result: result)
        }
        return try enter(coroutine, .next, value, result: result, flags: .none)
    }

    /// Fast path for calling `.next()` on a generator suspended inside a synchronous `yield*` chain.
    /// Avoids tearing down and re-entering every ancestor generator frame on each yield.
    @inline(never)
    private func enterDelegated(
        _ coroutine: JSCoroutine,
        _ value: JSValue,
        result: UnsafeMutablePointer<JSValue>
    ) throws -> JSFramePointer {
        try checkStack()
        let slot = try executionState.pointee.frameStack.reserve(1)
        defer { executionState.pointee.frameStack.release(slot, count: 1) }
        let output = try runDelegated(coroutine, value, slot: slot)
        let outcome = deliveredOutcome
        let caller = executionState.pointee.frame.unsafelyUnwrapped
        let pc = caller.pointee.instruction.unsafelyUnwrapped
        switch unsafeBitCast(UInt8(truncatingIfNeeded: pc.pointee), to: JSOpcode.self) {
        case .iteratorNext, .iteratorValue:
            try deliver(output, outcome, toIteration: caller, pc, result)
            return caller
        default:
            if outcome == .result {
                result.store(output)
            } else {
                storeIteratorResult(output, done: outcome == .returned, into: result)
            }
            caller.pointee.instruction = pc + callStep(of: pc)
            return caller
        }
    }

    /// Resumes a generator from other code and returns what it hands over.
    func resume(_ coroutine: JSCoroutine, _ operation: JSIteratorOperation, _ value: JSValue) throws -> (
        value: JSValue, outcome: JSCoroutine.Outcome
    ) {
        if coroutine.state == .start, operation != .next { coroutine.complete() }
        switch coroutine.state {
        case .running: throw JSError.type("generator is already running")
        case .completed, .draining:
            if operation == .throw { throw JSThrow(value: value) }
            return (operation == .return ? value : .undefined, .returned)
        case .start, .yielded, .awaiting: break
        }
        return (try run(coroutine, operation, value), deliveredOutcome)
    }

    /// Goes on with an async function after its `await`, in a job of its own.
    func settle(_ coroutine: JSCoroutine, _ operation: JSIteratorOperation, _ value: JSValue) throws {
        if let requests = coroutine.requests {
            return try settle(coroutine, requests, operation, value)
        }
        guard coroutine.state == .awaiting else { return }
        do {
            _ = try run(coroutine, operation, value, fromMicrotask: true)
        } catch {
            // If entering the frame threw before running, settle the promise instead of wedging it.
            if coroutine.state == .awaiting {
                coroutine.state = .completed
                if let promise = coroutine.promise {
                    if let reason = catchValue(for: error) {
                        try rejectPromise(promise, reason: reason)
                        return
                    }
                }
            }
            throw error
        }
    }

    private func run(
        _ coroutine: JSCoroutine,
        _ operation: JSIteratorOperation,
        _ value: JSValue,
        fromMicrotask: Bool = false
    ) throws -> JSValue {
        try checkStack()
        let slot = try executionState.pointee.frameStack.reserve(1)
        // The function has stopped or ended when an error arrives here, and has left plain values.
        defer { executionState.pointee.frameStack.release(slot, count: 1) }
        if operation == .next, coroutine.state == .yielded, !coroutine.isAsyncGenerator,
            coroutine.operation == .next, coroutine.delegate != nil
        {
            return try runDelegated(coroutine, value, slot: slot)
        }
        coroutine.delegate = nil
        let frame = try enter(coroutine, operation, value, result: slot, flags: .isEntry)
        if fromMicrotask, frame.pointee.caller == nil {
            let pool = JSCoroutineBufferPool.current()
            let previousEntry = pool.microtaskEntryFrame
            pool.microtaskEntryFrame = frame
            defer { pool.microtaskEntryFrame = previousEntry }
            if operation == .throw, coroutine.operation == .next {
                if executionState.pointee.hasUnwinding { endUnwinding() }
                if let target = raise(value) {
                    try execute(target)
                } else if let failure = executionState.pointee.failure {
                    executionState.pointee.failure = nil
                    throw failure
                }
            } else {
                try execute(frame)
            }
            return slot.take()
        }
        if operation == .throw, coroutine.operation == .next {
            if executionState.pointee.hasUnwinding { endUnwinding() }
            if let target = raise(value) {
                try execute(target)
            } else if let failure = executionState.pointee.failure {
                executionState.pointee.failure = nil
                throw failure
            }
        } else {
            try execute(frame)
        }
        return slot.take()
    }

    /// Fast delegate forwarding: walk down active synchronous `yield*` links so per-yield
    /// suspend/enter is O(1) instead of O(depth).
    @inline(never)
    private func runDelegated(
        _ coroutine: JSCoroutine,
        _ value: JSValue,
        slot: UnsafeMutablePointer<JSValue>
    ) throws -> JSValue {
        try step()
        let pool = JSCoroutineBufferPool.current()
        let base = pool.delegateChainCount
        var current = Unmanaged.passUnretained(coroutine)
        while let next = current._withUnsafeGuaranteedRef({ $0.delegate }) {
            let canFollow = next._withUnsafeGuaranteedRef {
                $0.state == .yielded && !$0.isAsyncGenerator && $0.operation == .next
            }
            guard canFollow else {
                current._withUnsafeGuaranteedRef { $0.delegate = nil }
                break
            }
            current._withUnsafeGuaranteedRef { $0.state = .running }
            pool.pushDelegate(current)
            current = next
        }
        defer {
            while pool.delegateChainCount > base {
                pool.popDelegate()._withUnsafeGuaranteedRef { $0.state = .yielded }
            }
        }
        var currentOp: JSIteratorOperation = .next
        var currentValue = value
        var afterYieldStar = false
        var throwingAtYieldStar = false
        while true {
            do {
                let frame = try current._withUnsafeGuaranteedRef {
                    try enter(
                        $0,
                        currentOp,
                        currentValue,
                        result: slot,
                        flags: .isEntry,
                        afterYieldStar: afterYieldStar,
                        throwingAtYieldStar: throwingAtYieldStar
                    )
                }
                if throwingAtYieldStar {
                    if executionState.pointee.hasUnwinding { endUnwinding() }
                    if let target = raise(currentValue) {
                        try execute(target)
                    } else if let failure = executionState.pointee.failure {
                        executionState.pointee.failure = nil
                        throw failure
                    }
                } else {
                    try execute(frame)
                }
                let output = slot.take()
                if deliveredOutcome == .returned, pool.delegateChainCount > base {
                    let parentRef = pool.popDelegate()
                    parentRef._withUnsafeGuaranteedRef { parent in
                        parent.delegate = nil
                        if var finished = parent.ownedDelegate {
                            parent.ownedDelegate = nil
                            if finished.state == .completed, finished.requests == nil,
                                finished.count == 0, finished.registers == nil,
                                finished.ownedDelegate == nil, finished.generatorPrototype == nil,
                                finished.pendingErrors.isEmpty, isKnownUniquelyReferenced(&finished)
                            {
                                pool.pushCoroutine(finished)
                            }
                        }
                        parent.state = .yielded
                    }
                    current = parentRef
                    currentOp = .next
                    currentValue = output
                    afterYieldStar = true
                    throwingAtYieldStar = false
                    continue
                }
                return output
            } catch {
                if pool.delegateChainCount > base, let thrown = catchValue(for: error) {
                    let parentRef = pool.popDelegate()
                    parentRef._withUnsafeGuaranteedRef { parent in
                        parent.delegate = nil
                        if var finished = parent.ownedDelegate {
                            parent.ownedDelegate = nil
                            if finished.state == .completed, finished.requests == nil,
                                finished.count == 0, finished.registers == nil,
                                finished.ownedDelegate == nil, finished.generatorPrototype == nil,
                                finished.pendingErrors.isEmpty, isKnownUniquelyReferenced(&finished)
                            {
                                pool.pushCoroutine(finished)
                            }
                        }
                        parent.state = .yielded
                    }
                    current = parentRef
                    currentOp = .next
                    currentValue = thrown
                    afterYieldStar = false
                    throwingAtYieldStar = true
                    continue
                }
                while pool.delegateChainCount > base {
                    pool.popDelegate()._withUnsafeGuaranteedRef { parent in
                        parent.delegate = nil
                        parent.state = .yielded
                    }
                }
                throw error
            }
        }
    }

    /// The `next` method of a generator that is its own iterator, or nil if finding it could run a script.
    func plainNext(of generator: JSObject) -> JSValue? {
        guard generator.coroutine != nil, let iteratorIdentity else { return nil }
        let state = executionState
        let protoMatches: Bool
        if let ownProto = generator.prototypeRef {
            protoMatches =
                ownProto._withUnsafeGuaranteedRef {
                    $0.prototypeRef?.toOpaque()
                        == Unmanaged.passUnretained(generatorPrototypeObject).toOpaque()
                }
                && generatorPrototypeObject.prototypeRef?.toOpaque()
                    == Unmanaged.passUnretained(iteratorPrototype).toOpaque()
        } else {
            protoMatches = false
        }
        let isKnown =
            protoMatches && generator.shapeID == state.pointee.plainGenerator.receiver
            && withUnsafeBytes(of: state.pointee.plainGenerator.hops) { hops in
                generator.end(
                    of: hops.baseAddress.unsafelyUnwrapped.assumingMemoryBound(to: UInt32.self),
                    depth: 3
                )
            } != nil
        guard isKnown || rememberPlainGenerator(generator),
            case .object(let method)? = data(
                of: iteratorPrototype,
                .symbol(symbols.iterator),
                &state.pointee.generatorIterator
            ), method === iteratorIdentity
        else { return nil }
        return data(of: generatorPrototypeObject, .string("next"), &state.pointee.generatorNext)
    }

    @inline(never)
    private func rememberPlainGenerator(_ generator: JSObject) -> Bool {
        func hasNone(_ object: JSObject, before parent: JSObject) -> Bool {
            !object.isProxy && object.prototype === parent && object.ownProperty(.string("next")) == nil
                && object.ownProperty(.symbol(symbols.iterator)) == nil
        }
        guard let own = generator.prototype, hasNone(generator, before: own),
            hasNone(own, before: generatorPrototypeObject), !generatorPrototypeObject.isProxy,
            generatorPrototypeObject.prototype === iteratorPrototype,
            generatorPrototypeObject.ownProperty(.symbol(symbols.iterator)) == nil
        else { return false }
        if let receiver = generator.observedShapeID(absence: true),
            let hops = observedHops(of: generator, depth: 3, endLacksName: true)
        {
            executionState.pointee.plainGenerator = (receiver, hops)
        }
        return true
    }

    /// Whether a freshly created generator object with `proto` can skip `GetIterator` and
    /// `Generator.prototype.next` lookup because the prototype chain and methods are unmodified.
    @inline(__always)
    private func isPlainGeneratorPrototype(_ proto: JSObject) -> Bool {
        guard let iteratorIdentity, !proto.isProxy,
            proto.prototypeRef?.toOpaque() == Unmanaged.passUnretained(generatorPrototypeObject).toOpaque(),
            !generatorPrototypeObject.isProxy,
            generatorPrototypeObject.prototypeRef?.toOpaque()
                == Unmanaged.passUnretained(iteratorPrototype).toOpaque(),
            proto.shape.isEmptyRoot
                || ((!proto.hasStoredSymbols || proto.ownProperty(.symbol(symbols.iterator)) == nil)
                    && proto.ownProperty(.string("next")) == nil),
            !generatorPrototypeObject.hasStoredSymbols
                || generatorPrototypeObject.ownProperty(.symbol(symbols.iterator)) == nil
        else { return false }
        let state = executionState
        guard
            case .object(let iterMethod)? = data(
                of: iteratorPrototype,
                .symbol(symbols.iterator),
                &state.pointee.generatorIterator
            ), iterMethod === iteratorIdentity,
            case .object(let nextMethod)? = data(
                of: generatorPrototypeObject,
                .string("next"),
                &state.pointee.generatorNext
            ), nextMethod.asFunction?.forwarding == .resume
        else { return false }
        return true
    }

    /// Takes the captured prototype stored in `caller`'s `yieldStar` iteration slot when an
    /// `.isInlineYieldStar` frame first needs to materialize a `JSCoroutine`.
    @inline(__always)
    private func takeInlineGeneratorPrototype(of frame: JSFramePointer) -> JSObject? {
        guard let caller = frame.pointee.caller, let callerPC = caller.pointee.instruction,
            UInt8(truncatingIfNeeded: callerPC.pointee) == JSOpcode.yieldStar.rawValue
        else { return nil }
        let slot = register(2, caller, callerPC)
        guard case .object(let proto) = slot.pointee else { return nil }
        slot.store(.undefined)
        return proto
    }

    // MARK: Handing over

    /// Hands a value to the code that has resumed the function that has just been left. Returns the frame to
    /// go on in, or nil if other code has resumed it.
    private func deliver(
        _ value: JSValue,
        _ outcome: JSCoroutine.Outcome,
        to result: UnsafeMutablePointer<JSValue>,
        isEntry: Bool,
        isReturning: Bool = false,
        from yielded: Unmanaged<JSCoroutine>? = nil,
        ownedYielded: JSCoroutine? = nil
    ) -> JSFramePointer? {
        var result = result
        var isEntry = isEntry
        var previous = yielded
        var ownedPrevious = ownedYielded
        var previousReleased: Unmanaged<JSCoroutine>?
        defer { previousReleased?.release() }
        let execution = executionState
        while !isEntry, let caller = execution.pointee.frame {
            let pc = caller.pointee.instruction.unsafelyUnwrapped
            switch unsafeBitCast(UInt8(truncatingIfNeeded: pc.pointee), to: JSOpcode.self) {
            case .iteratorNext, .iteratorValue:
                do { try deliver(value, outcome, toIteration: caller, pc, result) } catch {
                    return recover(from: error, caller, pc)
                }
                return caller
            case .yieldStar where outcome == .returned:
                let iteration = register(2, caller, pc)
                if !iteration.isPlain { iteration.store(.undefined) }
                if !(iteration + 1).isPlain { (iteration + 1).store(.undefined) }
                result.store(value)
                caller.pointee.instruction = pc + (isReturning ? JSBytecode.yieldStarLength : Int(pc[4]))
                return caller
            case .yieldStar:
                // What a generator yields to a delegation leaves the outer generator the same way.
                let outer: JSCoroutine
                let outerRef: Unmanaged<JSCoroutine>
                let nextOwned: JSCoroutine?
                if caller.pointee.flags.contains(.isCoroutine) {
                    outerRef = caller.pointee.coroutine
                    outer = outerRef.takeUnretainedValue()
                    nextOwned = nil
                } else {
                    // Caller itself was entered via inline `yield*`; materialize its coroutine lazily.
                    let outerProto = takeInlineGeneratorPrototype(of: caller)
                    outer = JSCoroutine.takeSync(caller, prototype: outerProto)
                    outerRef = .passUnretained(outer)
                    nextOwned = outer
                }
                if outcome == .value, !caller.pointee.flags.contains(.isReturning),
                    outer.operation == .next,
                    let prev = previous?.takeUnretainedValue(),
                    prev.state == .yielded, !prev.isAsyncGenerator, prev.operation == .next
                {
                    outer.delegate = .passUnretained(prev)
                    outer.ownedDelegate = ownedPrevious
                } else {
                    outer.delegate = nil
                    outer.ownedDelegate = ownedPrevious
                }
                let oldReleased = previousReleased
                previousReleased = nil
                oldReleased?.release()
                previous = outerRef
                ownedPrevious = nextOwned
                result = caller.pointee.result
                isEntry = caller.pointee.flags.contains(.isEntry)
                previousReleased = suspend(
                    caller,
                    to: outer,
                    .yielded,
                    live: Int(pc[3]),
                    at: pc
                )
            default:
                if outcome == .result {
                    result.store(value)
                } else {
                    storeIteratorResult(value, done: outcome == .returned, into: result)
                }
                caller.pointee.instruction = pc + callStep(of: pc)
                return caller
            }
        }
        deliveredOutcome = outcome
        result.store(value)
        return nil
    }

    private func deliver(
        _ value: JSValue,
        _ outcome: JSCoroutine.Outcome,
        toIteration frame: JSFramePointer,
        _ pc: UnsafePointer<Int32>,
        _ result: UnsafeMutablePointer<JSValue>
    ) throws {
        let isLoop = UInt8(truncatingIfNeeded: pc.pointee) == JSOpcode.iteratorNext.rawValue
        var item: JSValue? = outcome == .returned ? nil : value
        if outcome == .result {
            do { item = try iteratorStepValue(value) } catch {
                endIteration(of: frame)
                throw error
            }
        }
        if let item {
            result.store(item)
            frame.pointee.instruction = pc + (isLoop ? 4 : 3)
        } else {
            endIteration(of: frame)
            if !isLoop { result.store(.undefined) }
            frame.pointee.instruction = pc + (isLoop ? Int(pc[3]) : 3)
        }
    }

    /// Marks the iteration of the instruction that a function runs as ended, so that nothing closes it.
    @inline(never)
    func endIteration(of frame: JSFramePointer) {
        guard let pc = frame.pointee.instruction else { return }
        switch unsafeBitCast(UInt8(truncatingIfNeeded: pc.pointee), to: JSOpcode.self) {
        case .iteratorNext, .iteratorValue: register(2, frame, pc).store(.undefined)
        default: break
        }
    }

    // MARK: Instructions

    // Each of these returns the frame to go on in, or nil if the function that `execute` has started
    // has been left.

    /// Stops a generator function that has its parameters and returns the generator to its caller.
    @inline(never)
    func createGenerator(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws -> JSFramePointer? {
        _ = begin(frame, pc)
        let window = frame.pointee.registers + JSBytecode.functionRegister
        guard case .object(let function) = window.pointee else { return frame }
        let known = data(of: function, .string("prototype"), &executionState.pointee.generatorPrototype)
        let isAsync = bytecode(of: frame).entry.isAsyncGenerator
        let isEntry = frame.pointee.flags.contains(.isEntry)

        // Direct `yield*` fast path: if the caller immediately feeds this fresh sync generator
        // into `getIterator -> loadUndefined -> yieldStar` and the generator prototype chain is
        // unmodified, run the body inline without allocating a generator JSObject or JSCoroutine.
        // If it returns without yielding, zero heap objects are allocated; if it suspends, its
        // JSCoroutine is materialized lazily and owned directly by the delegating parent.
        if !isAsync, !isEntry, case .object(let proto)? = known,
            let caller = frame.pointee.caller,
            caller.pointee.code._withUnsafeGuaranteedRef({ $0.jitEntry == nil }),
            let callerPC = caller.pointee.instruction
        {
            let getIterPC = callerPC + callStep(of: callerPC)
            if UInt8(truncatingIfNeeded: getIterPC.pointee) == JSOpcode.getIterator.rawValue {
                let loadUndefPC = getIterPC + 3
                let yieldStarPC = loadUndefPC + 2
                if UInt8(truncatingIfNeeded: loadUndefPC.pointee) == JSOpcode.loadUndefined.rawValue,
                    UInt8(truncatingIfNeeded: yieldStarPC.pointee) == JSOpcode.yieldStar.rawValue,
                    getIterPC[2] == loadUndefPC[1],
                    loadUndefPC[1] == yieldStarPC[1],
                    getIterPC[1] == yieldStarPC[2],
                    frame.pointee.result == register(2, caller, getIterPC),
                    isPlainGeneratorPrototype(proto)
                {
                    try step()
                    let iteration = register(2, caller, yieldStarPC)
                    iteration.store(.object(proto))
                    (iteration + 1).store(.undefined)
                    caller.pointee.instruction = yieldStarPC
                    frame.pointee.result = register(1, caller, yieldStarPC)
                    frame.pointee.flags = frame.pointee.flags.union(.isInlineYieldStar)
                    frame.pointee.instruction = pc + JSBytecode.createGeneratorLength
                    return frame
                }
            }
        }

        let proto: JSObject
        if case .object(let prototype)? = known {
            proto = prototype
        } else {
            proto = try prototype(forNew: function, default: generatorPrototype(isAsync: isAsync))
        }
        let iterator: JSObject
        if let pooled = realm.takeOrdinaryObject(prototype: proto, shape: realm.shapes.root(.ordinary)) {
            realm.add(pooled)
            iterator = pooled
        } else {
            iterator = makeObject(prototype: proto)
        }
        let coroutine = isAsync ? JSCoroutine(frame) : JSCoroutine.takeSync(frame)
        let result = frame.pointee.result
        _ = suspend(frame, to: coroutine, .start, live: Int(pc[1]), at: pc + JSBytecode.createGeneratorLength)
        iterator.coroutine = coroutine
        return returned(iterator, to: result, isEntry: isEntry)
    }

    /// Hands the object that a function makes for its caller to it, whose frame is the innermost one again.
    private func returned(
        _ object: JSObject,
        to result: UnsafeMutablePointer<JSValue>,
        isEntry: Bool
    ) -> JSFramePointer? {
        result.store(.object(object))
        guard !isEntry, let caller = executionState.pointee.frame else { return nil }
        let pc = caller.pointee.instruction.unsafelyUnwrapped
        caller.pointee.instruction = pc + callStep(of: pc)
        return caller
    }

    @inline(never)
    func yieldValue(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) -> JSFramePointer? {
        _ = begin(frame, pc)
        let slot = register(1, frame, pc)
        let result = frame.pointee.result
        let isEntry = frame.pointee.flags.contains(.isEntry)
        if !isEntry, frame.pointee.flags.contains(.isCoroutine), let caller = frame.pointee.caller,
            let next = caller.pointee.instruction,
            UInt8(truncatingIfNeeded: next.pointee) == JSOpcode.iteratorNext.rawValue
        {
            // The value of a loop moves from one register to the other.
            if !result.isPlain { result.end() }
            result.words.pointee = slot.words.pointee
            slot.setUndefined()
            let released = frame.pointee.coroutine._withUnsafeGuaranteedRef {
                suspend(frame, to: $0, .yielded, live: Int(pc[2]), at: pc)
            }
            released?.release()
            caller.pointee.instruction = next + 4
            return caller
        }
        let value = slot.take()
        if frame.pointee.flags.contains(.isCoroutine) {
            let yieldedRef = frame.pointee.coroutine
            let released = yieldedRef._withUnsafeGuaranteedRef {
                suspend(frame, to: $0, .yielded, live: Int(pc[2]), at: pc)
            }
            if isEntry {
                deliveredOutcome = .value
                result.store(value)
                released?.release()
                return nil
            }
            let next = deliver(value, .value, to: result, isEntry: false, from: yieldedRef)
            released?.release()
            return next
        }
        // Inline `yield*` generator suspending for the first time: materialize its coroutine lazily.
        let proto = takeInlineGeneratorPrototype(of: frame)
        let coroutine = JSCoroutine.takeSync(frame, prototype: proto)
        _ = suspend(frame, to: coroutine, .yielded, live: Int(pc[2]), at: pc)
        return deliver(
            value,
            .value,
            to: result,
            isEntry: isEntry,
            from: .passUnretained(coroutine),
            ownedYielded: coroutine
        )
    }

    /// Resumes the iterator that a generator delegates to, the way the generator was resumed.
    @inline(never)
    func yieldStar(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws -> JSFramePointer? {
        _ = begin(frame, pc)
        let slot = register(1, frame, pc)
        let iteration = register(2, frame, pc)
        let hasCoroutine = frame.pointee.flags.contains(.isCoroutine)
        // If an inline `yield*` delegate receives `.return()` or `.throw()`, materialize its
        // generator JSObject lazily using the captured `function.prototype` before forwarding.
        if case .undefined = iteration.pointee, hasCoroutine,
            let owned = frame.pointee.coroutine._withUnsafeGuaranteedRef({ coroutine -> JSCoroutine? in
                let owned = coroutine.ownedDelegate
                coroutine.ownedDelegate = nil
                return owned
            })
        {
            let proto = owned.generatorPrototype ?? generatorPrototypeObject
            owned.generatorPrototype = nil
            let materialized = makeObject(prototype: proto)
            materialized.coroutine = owned
            iteration.store(.object(materialized))
            let nextMethod =
                data(of: generatorPrototypeObject, .string("next"), &executionState.pointee.generatorNext)
                ?? .undefined
            (iteration + 1).store(nextMethod)
        }
        guard case .object(let iterator) = iteration.pointee else { return frame }
        let operation: JSIteratorOperation =
            hasCoroutine
            ? frame.pointee.coroutine._withUnsafeGuaranteedRef { coroutine in
                let operation = coroutine.operation
                coroutine.operation = .next
                return operation
            }
            : .next
        let received = slot.take()
        if case .number(let position) = iteration[1] {
            if operation == .next {
                guard let value = try nextValue(of: iteration) else {
                    frame.pointee.instruction = pc + Int(pc[4])
                    return frame
                }
                return stop(frame, pc, value, .value)
            }
            // The other operations look for a method of the iterator, so there has to be one.
            let made = arrayIterator(of: iterator, at: position)
            (iteration + 1).store(initialArrayIteratorNext.map(JSValue.object) ?? .undefined)
            iteration.store(.object(made))
            return try resumeDelegate(made, operation, received, frame, pc)
        }
        try step()
        if operation == .next, let inner = resumableUnretained(iterator, iteration + 1) {
            return try inner._withUnsafeGuaranteedRef { coroutine in
                if coroutine.state == .yielded, !coroutine.isAsyncGenerator,
                    coroutine.operation == .next, coroutine.delegate != nil
                {
                    try checkStack()
                    let temp = try executionState.pointee.frameStack.reserve(1)
                    defer { executionState.pointee.frameStack.release(temp, count: 1) }
                    let output = try runDelegated(coroutine, received, slot: temp)
                    let outcome = deliveredOutcome
                    if outcome == .returned {
                        slot.store(output)
                        frame.pointee.instruction = pc + Int(pc[4])
                        return frame
                    }
                    let outer: JSCoroutine
                    let outerRef: Unmanaged<JSCoroutine>
                    let ownedOuter: JSCoroutine?
                    if hasCoroutine {
                        outerRef = frame.pointee.coroutine
                        outer = outerRef.takeUnretainedValue()
                        ownedOuter = nil
                    } else {
                        let proto = takeInlineGeneratorPrototype(of: frame)
                        outer = JSCoroutine.takeSync(frame, prototype: proto)
                        outerRef = .passUnretained(outer)
                        ownedOuter = outer
                    }
                    if outcome == .value, !frame.pointee.flags.contains(.isReturning),
                        outer.operation == .next,
                        coroutine.state == .yielded, !coroutine.isAsyncGenerator,
                        coroutine.operation == .next
                    {
                        outer.delegate = .passUnretained(coroutine)
                    } else {
                        outer.delegate = nil
                    }
                    let outerResult = frame.pointee.result
                    let outerIsEntry = frame.pointee.flags.contains(.isEntry)
                    let released = suspend(frame, to: outer, .yielded, live: Int(pc[3]), at: pc)
                    let next = deliver(
                        output,
                        outcome,
                        to: outerResult,
                        isEntry: outerIsEntry,
                        from: outerRef,
                        ownedYielded: ownedOuter
                    )
                    released?.release()
                    return next
                }
                return try enter(coroutine, .next, received, result: slot, flags: .none)
            }
        }
        return try resumeDelegate(iterator, operation, received, frame, pc)
    }

    /// The same for an iterator that is not a generator or that gets another operation than `next`.
    private func resumeDelegate(
        _ iterator: JSObject,
        _ operation: JSIteratorOperation,
        _ received: JSValue,
        _ frame: JSFramePointer,
        _ pc: UnsafePointer<Int32>
    ) throws -> JSFramePointer? {
        let slot = register(1, frame, pc)
        let answer: JSValue
        if operation == .next {
            answer = try call(register(2, frame, pc)[1], this: .object(iterator), [received])
        } else {
            let method = try get(iterator, operation.rawValue)
            if JSInterpreter.isNullish(method) {
                if operation == .return {
                    slot.store(received)
                    frame.pointee.instruction = pc + JSBytecode.yieldStarLength
                    return frame
                }
                try iteratorClose(JSIteratorRecord(iterator: iterator, next: .undefined))
                throw JSError.type("delegate has no throw method")
            }
            if case .object(let function) = method, let inner = iterator.coroutine, inner.state == .yielded,
                iterator.realm === realm, !inner.isAsyncGenerator,
                function.asFunction?.forwarding
                    == (operation == .return ? .resumeWithReturn : .resumeWithThrow)
            {
                let isReturning = operation == .return
                let target = try enter(
                    inner,
                    operation,
                    received,
                    result: slot,
                    flags: isReturning ? .isReturning : .none
                )
                return isReturning || inner.operation == .throw ? target : raise(received)
            }
            answer = try call(method, this: .object(iterator), [received])
        }
        guard case .object(let object) = answer else {
            throw JSError.type("an iterator result must be an object")
        }
        let state = executionState
        let done = try data(of: object, .string("done"), &state.pointee.iteratorDone) ?? get(object, "done")
        if JSInterpreter.toBoolean(done) {
            slot.store(
                try data(of: object, .string("value"), &state.pointee.iteratorValue) ?? get(object, "value")
            )
            frame.pointee.instruction = pc + (operation == .return ? JSBytecode.yieldStarLength : Int(pc[4]))
            return frame
        }
        return stop(frame, pc, answer, .result)
    }

    /// Stops a generator with what the iterator that it delegates to has produced.
    private func stop(
        _ frame: JSFramePointer,
        _ pc: UnsafePointer<Int32>,
        _ value: JSValue,
        _ outcome: JSCoroutine.Outcome
    ) -> JSFramePointer? {
        let result = frame.pointee.result
        let isEntry = frame.pointee.flags.contains(.isEntry)
        if frame.pointee.flags.contains(.isCoroutine) {
            let released = frame.pointee.coroutine._withUnsafeGuaranteedRef {
                suspend(frame, to: $0, .yielded, live: Int(pc[3]), at: pc)
            }
            released?.release()
            return deliver(value, outcome, to: result, isEntry: isEntry)
        }
        let proto = takeInlineGeneratorPrototype(of: frame)
        let coroutine = JSCoroutine.takeSync(frame, prototype: proto)
        _ = suspend(frame, to: coroutine, .yielded, live: Int(pc[3]), at: pc)
        return deliver(
            value,
            outcome,
            to: result,
            isEntry: isEntry,
            from: .passUnretained(coroutine),
            ownedYielded: coroutine
        )
    }

    @inline(never)
    func returnFromGenerator(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) -> JSFramePointer? {
        let value = register(1, frame, pc).take()
        let result = frame.pointee.result
        let isEntry = frame.pointee.flags.contains(.isEntry)
        let isReturning = frame.pointee.flags.contains(.isReturning)
        if frame.pointee.scopeDepth > 0 { leaveScopes(frame) }
        completeCoroutine(of: frame)
        pop(frame)
        if isEntry {
            deliveredOutcome = .returned
            result.store(value)
            return nil
        }
        return deliver(value, .returned, to: result, isEntry: false, isReturning: isReturning)
    }

    /// Pops a normal-call frame (`flags == .none`, `scopeDepth == 0`) while keeping the caller's
    /// function/receiver window registers intact, matching `runReturn`/`runLeaving`.
    @inline(__always)
    private func popPreservingWindow(_ frame: JSFramePointer) -> JSFramePointer? {
        let state = executionState
        var register = frame.pointee.registers
        let end = register + frame.pointee.code._withUnsafeGuaranteedRef { $0.registerCount }
        while register < end {
            if !register.isPlain { register.end() }
            register += 1
        }
        state.pointee.frameStack.top = frame.pointee.callerTop.unsafelyUnwrapped
        state.pointee.callDepth = state.pointee.callDepth &- 1
        state.pointee.strict = frame.pointee.callerIsStrict
        let caller = frame.pointee.caller
        state.pointee.frame = caller
        state.pointee.frameStack.leave(frame)
        if !pendingErrors.isEmpty {
            while let last = pendingErrors.last, last.frame >= frame { pendingErrors.removeLast() }
        }
        return caller
    }

    // MARK: Async functions

    // An async function runs like any other one up to its first `await`. Only there does it get a
    // coroutine and a promise, and its caller goes on with the promise.

    @inline(never)
    func awaitValue(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws -> JSFramePointer? {
        let slot = register(1, frame, pc)
        let isCoroutine = frame.pointee.flags.contains(.isCoroutine)
        // When an already-suspended coroutine is running as the sole microtask in an unbounded
        // checkpoint, awaiting a primitive or already-settled pristine Promise resumes in place
        // without suspending, enqueueing a job, or copying registers out and back.
        if isCoroutine,
            frame.pointee.flags.contains(.isEntry),
            frame.pointee.caller == nil,
            pendingJobCount == 0,
            limits.maximumJobsPerCheckpoint == .max,
            limits.maximumQueuedJobs > 0,
            realm.allowsObjectPooling,
            realm.pendingFinalizationCount == 0,
            JSCoroutineBufferPool.current().microtaskEntryFrame == frame
        {
            if !slot.isObject {
                _ = begin(frame, pc)
                try step()
                sourceStack?.unwinding = nil
                frame.pointee.instruction = pc + JSBytecode.awaitLength
                return frame
            }
            if promiseConstructorGuard?.holds() == true {
                enum Settled {
                    case pending
                    case fulfilled(JSValue)
                    case rejected(JSValue)
                }
                let settled: Settled = slot.knownObject._withUnsafeGuaranteedRef { promise in
                    guard promise.kind == .promise,
                        promise.realm === realm,
                        promise.shape.isEmptyRoot,
                        isNativePromisePrototype(promise),
                        let slots = promise.promise
                    else { return .pending }
                    switch slots.state {
                    case .pending: return .pending
                    case .fulfilled:
                        slots.isHandled = true
                        return .fulfilled(slots.result)
                    case .rejected:
                        if !slots.isHandled {
                            slots.isHandled = true
                            promiseRejectionTracker?(.handled(promise))
                        }
                        return .rejected(slots.result)
                    }
                }
                switch settled {
                case .pending: break
                case .fulfilled(let value):
                    _ = begin(frame, pc)
                    try step()
                    recyclePromiseSlotIfUnique(slot)
                    slot.initialize(to: value)
                    sourceStack?.unwinding = nil
                    frame.pointee.instruction = pc + JSBytecode.awaitLength
                    return frame
                case .rejected(let reason):
                    _ = begin(frame, pc)
                    try step()
                    recyclePromiseSlotIfUnique(slot)
                    sourceStack?.unwinding = nil
                    if executionState.pointee.hasUnwinding { endUnwinding() }
                    return raise(reason)
                }
            }
        }
        _ = begin(frame, pc)
        if isCoroutine {
            let released = try frame.pointee.coroutine._withUnsafeGuaranteedRef { coroutine in
                if !slot.isObject {
                    try enqueue(.resume(coroutine), .next, slot.take())
                } else {
                    let nextPC = pc + JSBytecode.awaitLength
                    let attachedGeneratorRequest: Bool
                    if UInt8(truncatingIfNeeded: nextPC.pointee) == JSOpcode.iteratorResult.rawValue,
                        nextPC[1] == pc[1],
                        promiseConstructorGuard?.holds() == true,
                        limits.maximumQueuedJobs > 0
                    {
                        attachedGeneratorRequest = slot.knownObject._withUnsafeGuaranteedRef { promise in
                            guard promise.kind == .promise,
                                promise.realm === realm,
                                promise.shape.isEmptyRoot,
                                isNativePromisePrototype(promise),
                                let slots = promise.promise,
                                slots.isGeneratorRequest,
                                slots.state == .pending,
                                !slots.hasFirst, !slots.hasExtra
                            else { return false }
                            slots.setFirstReaction(
                                fulfill: .resume(coroutine),
                                reject: .resume(coroutine),
                                destination: .none
                            )
                            slots.isHandled = true
                            return true
                        }
                    } else {
                        attachedGeneratorRequest = false
                    }
                    if attachedGeneratorRequest {
                        slot.end()
                    } else {
                        try resume(coroutine, when: slot.pointee)
                        recyclePromiseSlotIfUnique(slot)
                    }
                }
                return suspend(frame, to: coroutine, .awaiting, live: Int(pc[2]), at: pc)
            }
            released?.release()
            return nil
        }
        let coroutine = JSCoroutine.takeSync(frame)
        let promise = makePromise()
        coroutine.promise = promise
        if !slot.isObject {
            try enqueue(.resume(coroutine), .next, slot.take())
        } else {
            try resume(coroutine, when: slot.pointee)
            recyclePromiseSlotIfUnique(slot)
        }
        let result = frame.pointee.result
        let isEntry = frame.pointee.flags.contains(.isEntry)
        let released = suspend(frame, to: coroutine, .awaiting, live: Int(pc[2]), at: pc)
        released?.release()
        return returned(promise, to: result, isEntry: isEntry)
    }

    @inline(__always)
    private func canFuseImmediateAwait(
        of caller: JSFramePointer,
        nextPC: UnsafePointer<Int32>,
        result: UnsafeMutablePointer<JSValue>
    ) -> Bool {
        UInt8(truncatingIfNeeded: nextPC.pointee) == JSOpcode.await.rawValue
            && register(1, caller, nextPC) == result
            && caller.pointee.flags.contains(.isCoroutine)
            && caller.pointee.flags.contains(.isEntry)
            && caller.pointee.caller == nil
            && pendingJobCount == 0
            && limits.maximumJobsPerCheckpoint == .max
            && limits.maximumQueuedJobs > 0
            && realm.allowsObjectPooling
            && realm.pendingFinalizationCount == 0
            && promiseConstructorGuard?.holds() == true
            && JSCoroutineBufferPool.current().microtaskEntryFrame == caller
    }

    @inline(never)
    func returnFromAsync(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws -> JSFramePointer? {
        let flags = frame.pointee.flags
        let isStopped = flags.contains(.isCoroutine)
        let source = register(1, frame, pc)
        if !isStopped, !source.isObject {
            let result = frame.pointee.result
            let callerStep = Int(frame.pointee.callerStep)
            // Fast fusion: if our caller is an in-place-resumable async microtask whose very next
            // instruction awaits `result`, hand the primitive return value straight into `result`
            // and skip allocating, populating, and immediately destroying a temporary Promise.
            if flags.rawValue == 0, let caller = frame.pointee.caller,
                let callerPC = caller.pointee.instruction
            {
                let nextPC = callerPC + callerStep
                if canFuseImmediateAwait(of: caller, nextPC: nextPC, result: result) {
                    _ = begin(frame, pc)
                    try step()
                    if source.isPlain {
                        let words = source.words.pointee
                        source.setUndefined()
                        if frame.pointee.scopeDepth > 0 { leaveScopes(frame) }
                        _ = popPreservingWindow(frame)
                        if !result.isPlain { result.end() }
                        result.words.pointee = words
                    } else {
                        let value = source.take()
                        if frame.pointee.scopeDepth > 0 { leaveScopes(frame) }
                        _ = popPreservingWindow(frame)
                        result.store(value)
                    }
                    sourceStack?.unwinding = nil
                    caller.pointee.instruction = nextPC + JSBytecode.awaitLength
                    return caller
                }
            }
            let isEntry = flags.contains(.isEntry)
            if source.isPlain {
                let words = source.words.pointee
                source.setUndefined()
                if frame.pointee.scopeDepth > 0 { leaveScopes(frame) }
                let caller = flags.rawValue == 0 ? popPreservingWindow(frame) : pop(frame)
                // Reuse a uniquely-owned pristine fulfilled Promise already sitting in `result`
                // (e.g. `last = asyncFn(...)` in a loop) in place with zero allocation or ARC traffic.
                if result.isObject, realm.allowsObjectPooling, result.knownObject.isOnlyReference {
                    let reused = result.knownObject._withUnsafeGuaranteedRef { object -> Bool in
                        guard object.kind == .promise,
                            object.realm === realm,
                            !object.isRegistered,
                            !object.holdsObjects,
                            object.hasNoStoredValues,
                            object.extra == nil,
                            object.shape.isEmptyRoot,
                            !object.isWeakKey,
                            object.allowsPrivateElements,
                            isNativePromisePrototype(object),
                            let slots = object.promise,
                            slots.state == .fulfilled,
                            !slots.hasFirst, !slots.hasExtra,
                            slots.rejectionID == 0
                        else { return false }
                        slots.setPlainFulfilledResult(words)
                        return true
                    }
                    if reused {
                        guard !isEntry, let caller else { return nil }
                        let callerPC = caller.pointee.instruction.unsafelyUnwrapped
                        caller.pointee.instruction = callerPC + callerStep
                        return caller
                    }
                    recyclePromiseSlotIfUnique(result)
                }
                var copy = words
                let value = withUnsafeMutablePointer(to: &copy) { pointer in
                    pointer.withMemoryRebound(to: JSValue.self, capacity: 1) { $0.pointee }
                }
                let promise = makeFulfilledPromise(value)
                result.store(.object(promise))
                guard !isEntry, let caller else { return nil }
                let callerPC = caller.pointee.instruction.unsafelyUnwrapped
                caller.pointee.instruction = callerPC + callerStep
                return caller
            }
            let value = source.take()
            if frame.pointee.scopeDepth > 0 { leaveScopes(frame) }
            let caller = flags.rawValue == 0 ? popPreservingWindow(frame) : pop(frame)
            if result.isObject, realm.allowsObjectPooling, result.knownObject.isOnlyReference {
                let reused = result.knownObject._withUnsafeGuaranteedRef { object -> Bool in
                    guard object.kind == .promise,
                        object.realm === realm,
                        !object.isRegistered,
                        !object.holdsObjects,
                        object.hasNoStoredValues,
                        object.extra == nil,
                        object.shape.isEmptyRoot,
                        !object.isWeakKey,
                        object.allowsPrivateElements,
                        isNativePromisePrototype(object),
                        let slots = object.promise,
                        slots.state == .fulfilled,
                        !slots.hasFirst, !slots.hasExtra,
                        slots.rejectionID == 0
                    else { return false }
                    slots.isHandled = false
                    slots.result = value
                    return true
                }
                if reused {
                    guard !isEntry, let caller else { return nil }
                    let callerPC = caller.pointee.instruction.unsafelyUnwrapped
                    caller.pointee.instruction = callerPC + callerStep
                    return caller
                }
                recyclePromiseSlotIfUnique(result)
            }
            let promise = makeFulfilledPromise(value)
            result.store(.object(promise))
            guard !isEntry, let caller else { return nil }
            let callerPC = caller.pointee.instruction.unsafelyUnwrapped
            caller.pointee.instruction = callerPC + callerStep
            return caller
        }
        _ = begin(frame, pc)
        let value = source.take()
        let promise: JSObject
        if isStopped {
            promise = frame.pointee.coroutine._withUnsafeGuaranteedRef { $0.promise } ?? makePromise()
            try resolvePromise(promise, with: value)
        } else if case .object = value {
            promise = makePromise()
            try resolvePromise(promise, with: value)
        } else {
            promise = makeFulfilledPromise(value)
        }
        let result = frame.pointee.result
        let isEntry = flags.contains(.isEntry)
        if frame.pointee.scopeDepth > 0 { leaveScopes(frame) }
        completeCoroutine(of: frame)
        pop(frame)
        return isStopped ? nil : returned(promise, to: result, isEntry: isEntry)
    }

    /// Ends an async function that does not handle a value which is thrown. Its caller goes on.
    func reject(_ frame: JSFramePointer, _ reason: JSValue) throws -> JSFramePointer? {
        let flags = frame.pointee.flags
        let isStopped = flags.contains(.isCoroutine)
        let result = frame.pointee.result
        if !isStopped, flags.rawValue == 0, promiseRejectionTracker == nil,
            let caller = frame.pointee.caller, let callerPC = caller.pointee.instruction
        {
            let nextPC = callerPC + Int(frame.pointee.callerStep)
            if canFuseImmediateAwait(of: caller, nextPC: nextPC, result: result) {
                try step()
                unwind(to: caller)
                if !result.isPlain { result.end() }
                sourceStack?.unwinding = nil
                caller.pointee.instruction = nextPC
                if executionState.pointee.hasUnwinding { endUnwinding() }
                return raise(reason)
            }
        }
        let promise: JSObject
        if isStopped {
            promise = frame.pointee.coroutine._withUnsafeGuaranteedRef { $0.promise } ?? makePromise()
            try rejectPromise(promise, reason: reason)
        } else {
            promise = makeRejectedPromise(reason)
        }
        let isEntry = flags.contains(.isEntry)
        unwind(to: frame.pointee.caller)
        return isStopped ? nil : returned(promise, to: result, isEntry: isEntry)
    }

    // MARK: Async generators

    // Each request has a promise and waits in a list while the generator is busy with an earlier one.
    // Settling a promise can run a script that makes another request. The generator then still counts as
    // running, so that request only joins the list.

    /// Carries out `next`, `return` or `throw` of an async generator and returns the promise for it, or
    /// nil if the object is none that runs as bytecode.
    func request(_ iterator: JSObject, _ operation: JSIteratorOperation, _ value: JSValue) throws -> JSObject?
    {
        guard let coroutine = iterator.coroutine, let requests = coroutine.requests else { return nil }
        guard requests.count < limits.maximumQueuedJobs else {
            throw JSError.budgetExceeded("maximumQueuedJobs reached")
        }
        if coroutine.state == .start, operation != .next { coroutine.complete() }
        let requestPromise = makePromise()
        requestPromise.promise?.isGeneratorRequest = true
        let request = JSGeneratorRequests.Request(
            operation: operation,
            value: value,
            promise: requestPromise
        )
        switch coroutine.state {
        case .awaiting, .running, .draining: requests.append(request)
        case .start, .yielded:
            requests.append(request)
            do { try go(on: coroutine, requests, operation, value) } catch {
                // The generator has not been entered and stays as it was.
                guard coroutine.state != .completed, let reason = catchValue(for: error) else { throw error }
                _ = requests.removeFirst()
                try rejectPromise(request.promise, reason: reason)
            }
        case .completed:
            requests.append(request)
            try drain(coroutine, requests)
        }
        return request.promise
    }

    private func go(
        on coroutine: JSCoroutine,
        _ requests: JSGeneratorRequests,
        _ operation: JSIteratorOperation,
        _ value: JSValue,
        fromMicrotask: Bool = false
    ) throws {
        do { _ = try run(coroutine, operation, value, fromMicrotask: fromMicrotask) } catch {
            // No request is answered after an error that a script cannot observe.
            if coroutine.state == .completed { requests.removeAll() }
            throw error
        }
    }

    private func settle(
        _ coroutine: JSCoroutine,
        _ requests: JSGeneratorRequests,
        _ operation: JSIteratorOperation,
        _ value: JSValue
    ) throws {
        switch coroutine.state {
        case .awaiting:
            do {
                try go(on: coroutine, requests, operation, value, fromMicrotask: true)
            } catch {
                // Pre-entry failure before the frame ran: reject head request instead of wedging the queue.
                if coroutine.state == .awaiting {
                    guard let reason = catchValue(for: error) else {
                        requests.removeAll()
                        coroutine.state = .completed
                        throw error
                    }
                    if let request = requests.removeFirst() {
                        try rejectPromise(request.promise, reason: reason)
                    }
                    try drain(coroutine, requests)
                    return
                }
                throw error
            }
        case .draining:
            // The value of a `return` has settled, for which no statement of the generator runs.
            do {
                if let request = requests.removeFirst() {
                    if operation == .throw {
                        try rejectPromise(request.promise, reason: value)
                    } else {
                        try resolvePromise(request.promise, with: iteratorResult(value, done: true))
                    }
                }
                try drain(coroutine, requests)
            } catch {
                requests.removeAll()
                coroutine.state = .completed
                throw error
            }
        default: break
        }
    }

    /// Answers the requests to a generator that has ended, up to a `return`, whose value has to settle.
    private func drain(_ coroutine: JSCoroutine, _ requests: JSGeneratorRequests) throws {
        coroutine.state = .draining
        do {
            while let request = requests.first {
                if request.operation == .return {
                    do { return try resume(coroutine, when: request.value) } catch {
                        guard let reason = catchValue(for: error) else { throw error }
                        _ = requests.removeFirst()
                        try rejectPromise(request.promise, reason: reason)
                        continue
                    }
                }
                _ = requests.removeFirst()
                if request.operation == .throw {
                    try rejectPromise(request.promise, reason: request.value)
                } else {
                    let stepResult = iteratorResult(.undefined, done: true)
                    if objectPrototypeHasNoThen {
                        try fulfillPromise(request.promise, value: stepResult)
                    } else {
                        try resolvePromise(request.promise, with: stepResult)
                    }
                }
            }
        } catch {
            requests.removeAll()
            coroutine.state = .completed
            throw error
        }
        coroutine.state = .completed
    }

    /// Answers a request with a value and goes on with the next one, or stops.
    @inline(never)
    func yieldAsync(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws -> JSFramePointer? {
        _ = begin(frame, pc)
        let slot = register(1, frame, pc)
        let value = slot.take()
        let resultSlot = frame.pointee.result
        let pool = JSCoroutineBufferPool.current()
        let canHandoff =
            frame.pointee.flags.contains(.isEntry)
            && frame.pointee.caller == nil
            && pendingJobCount == 0
            && limits.maximumJobsPerCheckpoint == .max
            && limits.maximumQueuedJobs > 0
            && realm.allowsObjectPooling
            && realm.pendingFinalizationCount == 0
            && pool.microtaskEntryFrame == frame
        var released: Unmanaged<JSCoroutine>?
        var handoffWaiter: JSCoroutine?
        var handoffResult: JSValue = .undefined
        var handoffSkipIteratorResult = false
        let nextFrame: JSFramePointer? = try frame.pointee.coroutine._withUnsafeGuaranteedRef { coroutine in
            guard let requests = coroutine.requests else { return nil }
            var reqPromise = requests.removeFirstPromise()
            if reqPromise != nil {
                var recycled = false
                if canHandoff, requests.first == nil, objectPrototypeHasNoThen {
                    do {
                        if let slots = reqPromise!.promise, slots.state == .pending,
                            slots.hasFirst, !slots.hasExtra,
                            case .resume(let waiter) = slots.firstFulfill,
                            waiter.state == .awaiting, !waiter.isAsyncGenerator
                        {
                            let waiterPC = waiter.instruction
                            let waiterNextPC = waiterPC + JSBytecode.awaitLength
                            if Unmanaged.passUnretained(reqPromise!).isOnlyReference,
                                UInt8(truncatingIfNeeded: waiterPC.pointee) == JSOpcode.await.rawValue,
                                UInt8(truncatingIfNeeded: waiterNextPC.pointee)
                                    == JSOpcode.iteratorResult.rawValue,
                                waiterNextPC[1] == waiterPC[1]
                            {
                                // `reqPromise` is unreachable outside this request and `waiter`
                                // immediately unpacks `{ value, done: false }` into the same
                                // register, so hand `value` straight across and recycle `reqPromise`.
                                _ = slots.takeFirstFulfillAndClear()
                                handoffWaiter = waiter
                                handoffResult = value
                                handoffSkipIteratorResult = true
                                recycled = true
                            } else {
                                let stepResult = iteratorResult(value, done: false)
                                slots.state = .fulfilled
                                slots.result = stepResult
                                if !reqPromise!.isRegistered { reqPromise!.registerInRealm() }
                                _ = slots.takeFirstFulfillAndClear()
                                handoffWaiter = waiter
                                handoffResult = stepResult
                            }
                        }
                    }
                    if recycled {
                        recyclePromiseIfUnique(&reqPromise)
                    } else if handoffWaiter == nil {
                        let stepResult = iteratorResult(value, done: false)
                        try fulfillPromise(reqPromise!, value: stepResult)
                    }
                } else {
                    let stepResult = iteratorResult(value, done: false)
                    if objectPrototypeHasNoThen {
                        try fulfillPromise(reqPromise!, value: stepResult)
                    } else {
                        try resolvePromise(reqPromise!, with: stepResult)
                    }
                }
            }
            guard let request = requests.first else {
                released = suspend(frame, to: coroutine, .yielded, live: Int(pc[2]), at: pc)
                return nil
            }
            slot.store(request.value)
            if request.operation == .throw { return raise(request.value) }
            frame.pointee.instruction =
                pc + (request.operation == .next ? Int(pc[3]) : JSBytecode.yieldLength)
            return frame
        }
        released?.release()
        if let waiter = handoffWaiter {
            sourceStack?.unwinding = nil
            do {
                try step()
                let waiterFrame = try enter(waiter, .next, handoffResult, result: resultSlot, flags: .isEntry)
                if handoffSkipIteratorResult {
                    waiterFrame.pointee.instruction = waiterFrame.pointee.instruction.unsafelyUnwrapped + 4
                }
                pool.microtaskEntryFrame = waiterFrame
                return waiterFrame
            } catch {
                if waiter.state == .awaiting {
                    if let reason = catchValue(for: error) {
                        waiter.state = .completed
                        if let promise = waiter.promise {
                            try rejectPromise(promise, reason: reason)
                            return nil
                        }
                    } else {
                        let fallback =
                            handoffSkipIteratorResult
                            ? iteratorResult(handoffResult, done: false) : handoffResult
                        try? enqueue(.resume(waiter), .next, fallback)
                    }
                }
                throw error
            }
        }
        return nextFrame
    }

    @inline(never)
    func returnFromAsyncGenerator(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let value = register(1, frame, pc).take()
        try frame.pointee.coroutine._withUnsafeGuaranteedRef { coroutine in
            guard let requests = coroutine.requests else { return }
            coroutine.state = .draining
            do {
                if let request = requests.removeFirst() {
                    let stepResult = iteratorResult(value, done: true)
                    if objectPrototypeHasNoThen {
                        try fulfillPromise(request.promise, value: stepResult)
                    } else {
                        try resolvePromise(request.promise, with: stepResult)
                    }
                }
                try drain(coroutine, requests)
            } catch {
                requests.removeAll()
                coroutine.state = .completed
                throw error
            }
        }
        if frame.pointee.scopeDepth > 0 { leaveScopes(frame) }
        completeCoroutine(of: frame)
        pop(frame)
    }

    /// Ends an async generator that does not handle a value which is thrown.
    func rejectRequest(_ frame: JSFramePointer, _ reason: JSValue) throws {
        try frame.pointee.coroutine._withUnsafeGuaranteedRef { coroutine in
            guard let requests = coroutine.requests else { return }
            coroutine.state = .draining
            do {
                if let request = requests.removeFirst() {
                    try rejectPromise(request.promise, reason: reason)
                }
                try drain(coroutine, requests)
            } catch {
                requests.removeAll()
                coroutine.state = .completed
                throw error
            }
        }
        unwind(to: frame.pointee.caller)
    }
}
