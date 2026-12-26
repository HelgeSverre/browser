import Darwin

/// What every form of compiled code tells a call of its function and the traces of it.
class JSCode {
    /// Whether this is a `JSBytecode`. Otherwise it is a `JSCompiledFunction`.
    final let isBytecode: Bool
    /// The name that traces show.
    final let name: String?
    final let strict: Bool
    /// The script or module that defined the function.
    final let referrer: JSDynamicImportReferrer?
    /// The first registers receive the arguments.
    final let parameterCount: Int
    final let registerCount: Int
    /// The register that a `return` of a `JSCompiledFunction` stores its value in, or 0.
    final let resultRegister: Int
    /// The parameter list needs every argument, including those without a parameter.
    final let needsArguments: Bool
    /// The function or its closures read `this` or the function object.
    final let needsReceiver: Bool
    /// What `JSInterpreter.charge` takes when the body starts.
    final let entrySteps: Int

    init(
        isBytecode: Bool,
        name: String?,
        strict: Bool,
        referrer: JSDynamicImportReferrer?,
        parameterCount: Int,
        registerCount: Int,
        resultRegister: Int,
        needsArguments: Bool,
        needsReceiver: Bool,
        entrySteps: Int
    ) {
        self.isBytecode = isBytecode
        self.name = name
        self.strict = strict
        self.referrer = referrer
        self.parameterCount = parameterCount
        self.registerCount = registerCount
        self.resultRegister = resultRegister
        self.needsArguments = needsArguments
        self.needsReceiver = needsReceiver
        self.entrySteps = entrySteps
    }
}

/// The state of one running compiled function, in the frame region of `JSFrameStack`. Every field is
/// plain memory, so entering and leaving a function counts no references for the frame itself.
struct JSFrame {
    struct Flags {
        let rawValue: UInt8
        static let none = Flags(rawValue: 0)
        /// Code outside of the loop has started the function and receives its result.
        static let isEntry = Flags(rawValue: 1)
        /// `new` has started the function.
        static let constructs = Flags(rawValue: 2)
        /// The call that entered the function has failed before its first instruction.
        static let hasNotStarted = Flags(rawValue: 4)

        @inline(__always)
        func contains(_ flag: Flags) -> Bool { rawValue & flag.rawValue != 0 }

        @inline(__always)
        func union(_ other: Flags) -> Flags { Flags(rawValue: rawValue | other.rawValue) }
    }

    var registers: UnsafeMutablePointer<JSValue>
    /// The innermost environment record, from `JSScope.reference`. In a tree, a block that creates a
    /// record holds it while this points to it.
    var scope: UnsafeMutableRawPointer
    /// The source site being evaluated, for traces of a `JSCompiledFunction`.
    var site: Unmanaged<JSSourceSite>?
    /// The instruction of a `JSBytecode` that runs. It is up to date while code outside the loop runs
    /// that can throw, call a function or take a trace.
    var instruction: UnsafePointer<Int32>?
    /// The target of a labeled completion.
    var label: Int32 = -1
    /// The records that the function and its blocks have entered as bytecode. While there are any, the
    /// frame holds one reference to the innermost, which holds the others.
    var scopeDepth: Int32 = 0
    var flags = Flags.none
    /// `ExecutionState.strict` before the call of a `JSBytecode`.
    var callerIsStrict = false
    /// Where the registers in use ended before the call of a `JSBytecode`.
    var callerTop: UnsafeMutablePointer<JSValue>?
    /// Every argument, for the parameter list of a `JSCompiledFunction` that needs them.
    var arguments: UnsafePointer<[JSValue]>?
    /// The register that receives the value of a `return` completion. For a `JSBytecode` it is a register
    /// of its caller.
    var result: UnsafeMutablePointer<JSValue>
    var code: Unmanaged<JSCode>
    /// The next compiled function on the stack.
    var caller: JSFramePointer?
    /// The number of evaluated functions below this one.
    var sourceDepth: Int

    @inline(__always) var environment: JSScope { JSScope.record(of: scope) }

    /// The frame of a `JSCompiledFunction`.
    init(
        registers: UnsafeMutablePointer<JSValue>,
        scope: UnsafeMutableRawPointer,
        arguments: UnsafePointer<[JSValue]>?,
        result: UnsafeMutablePointer<JSValue>,
        code: Unmanaged<JSCode>,
        caller: JSFramePointer?,
        sourceDepth: Int
    ) {
        self.registers = registers
        self.scope = scope
        self.arguments = arguments
        self.result = result
        self.code = code
        self.caller = caller
        self.sourceDepth = sourceDepth
    }
}

typealias JSFramePointer = UnsafeMutablePointer<JSFrame>

extension UnsafeMutablePointer<JSFrame> {
    /// Makes memory without a value the frame of a `JSBytecode` in front of its first instruction. It
    /// stores each field in place, because a frame that is built first is copied as a whole.
    @_transparent
    func start(
        _ code: Unmanaged<JSCode>,
        at instruction: UnsafePointer<Int32>,
        registers: UnsafeMutablePointer<JSValue>,
        scope: UnsafeMutableRawPointer,
        flags: JSFrame.Flags,
        callerIsStrict: Bool,
        callerTop: UnsafeMutablePointer<JSValue>,
        result: UnsafeMutablePointer<JSValue>,
        caller: JSFramePointer?,
        sourceDepth: Int
    ) {
        pointee.registers = registers
        pointee.scope = scope
        pointee.site = nil
        pointee.instruction = instruction
        pointee.label = -1
        pointee.scopeDepth = 0
        pointee.flags = flags
        pointee.callerIsStrict = callerIsStrict
        pointee.callerTop = callerTop
        pointee.arguments = nil
        pointee.result = result
        pointee.code = code
        pointee.caller = caller
        pointee.sourceDepth = sourceDepth
    }
}

/// The registers and frames of the compiled functions that run in one interpreter.
///
/// Both grow in address space of their own and never move, so a pointer to a register or a frame is
/// good until its function returns. Memory is used only as far as calls have reached.
struct JSFrameStack {
    /// `maximumCallDepth` has no limit by default, so these sizes end runaway recursion where calls
    /// take no room on the native stack. The frames are enough for more than 100,000 calls, and the
    /// registers for as many calls of a function with 200 local names. Pages that no call reaches cost
    /// no memory.
    private static let registerBytes = 512 << 20
    private static let frameBytes = 16 << 20

    private var registers: JSStackRegion
    private var frames: JSStackRegion

    init(registerBytes: Int = registerBytes, frameBytes: Int = frameBytes) {
        registers = JSStackRegion(capacity: registerBytes, step: 1 << 20)
        frames = JSStackRegion(capacity: frameBytes, step: 1 << 18)
    }

    /// Registers that hold `undefined`, above all others that are in use.
    @inline(__always)
    mutating func reserve(_ count: Int) throws -> UnsafeMutablePointer<JSValue> {
        guard let start = registers.take(count &* MemoryLayout<JSValue>.stride) else {
            throw Self.exhausted()
        }
        let values = start.assumingMemoryBound(to: JSValue.self)
        values.initialize(repeating: .undefined, count: count)
        return values
    }

    /// Functions end in the reverse order of their start.
    @inline(__always)
    mutating func release(_ values: UnsafeMutablePointer<JSValue>, count: Int) {
        assert(registers.top == UnsafeMutableRawPointer(values + count), "registers above these are in use")
        values.deinitializeRegisters(count: count)
        registers.top = UnsafeMutableRawPointer(values)
    }

    /// The first register that is not in use.
    var top: UnsafeMutablePointer<JSValue> {
        @_transparent get { registers.top.assumingMemoryBound(to: JSValue.self) }
        @_transparent set { registers.top = UnsafeMutableRawPointer(newValue) }
    }

    /// Makes sure that the registers up to `end` are in use. The new ones hold `undefined`.
    mutating func grow(to end: UnsafeMutablePointer<JSValue>) throws {
        if end > top { _ = try reserve(end - top) }
    }

    /// Makes the memory up to `end` available for the registers of a call.
    @inline(__always)
    mutating func reach(_ end: UnsafeMutablePointer<JSValue>) throws {
        guard registers.isOpen(upTo: UnsafeMutableRawPointer(end)) else { return try extend(to: end) }
    }

    @inline(never)
    private mutating func extend(to end: UnsafeMutablePointer<JSValue>) throws {
        let top = registers.top
        guard registers.take(UnsafeMutableRawPointer(end) - top) != nil else { throw Self.exhausted() }
        registers.top = top
    }

    /// The place of the next frame. The caller initializes it.
    @inline(__always)
    mutating func push() throws -> JSFramePointer {
        let size = MemoryLayout<JSFrame>.stride
        guard let start = frames.takeOpen(size) else { return try pushExtending() }
        return start.assumingMemoryBound(to: JSFrame.self)
    }

    @inline(never)
    private mutating func pushExtending() throws -> JSFramePointer {
        guard let start = frames.take(MemoryLayout<JSFrame>.stride) else { throw Self.exhausted() }
        return start.assumingMemoryBound(to: JSFrame.self)
    }

    @inline(__always)
    mutating func pop(_ frame: JSFramePointer) {
        assert(frames.top == UnsafeMutableRawPointer(frame + 1), "frames above this one are in use")
        frames.top = UnsafeMutableRawPointer(frame)
    }

    // What follows is for `JSInterpreter.execute`, which enters and leaves a function without a call.

    /// Whether the registers up to `end` need no more memory.
    @_transparent
    func holdsRegisters(upTo end: UnsafeMutablePointer<JSValue>) -> Bool {
        UnsafeMutableRawPointer(end) <= registers.end
    }

    /// The place of the next frame, or nil if it needs more memory. `enter` makes it the innermost.
    @_transparent
    var openFrame: JSFramePointer? {
        let top = frames.top
        guard MemoryLayout<JSFrame>.stride < frames.end - top else { return nil }
        return top.assumingMemoryBound(to: JSFrame.self)
    }

    @_transparent
    mutating func enter(_ frame: JSFramePointer) { frames.top = UnsafeMutableRawPointer(frame + 1) }

    @_transparent
    mutating func leave(_ frame: JSFramePointer) { frames.top = UnsafeMutableRawPointer(frame) }

    @inline(never)
    private static func exhausted() -> JSError { .range("call nesting is too deep") }

    /// Gives the memory back that only unusually deep calls have needed.
    @inline(__always)
    mutating func trim() {
        if registers.isExtended { registers.trim() }
        if frames.isExtended { frames.trim() }
    }

    func deallocate() {
        registers.unmap()
        frames.unmap()
    }

    /// The bytes that calls can use without asking for more, for registers and frames.
    var extent: Int { registers.extent + frames.extent }
}

/// A stack in reserved address space. The part up to `end` is open for use, and grows in steps.
private struct JSStackRegion {
    private let capacity: Int
    /// A multiple of the page size. The first step stays open once it has been used.
    private let step: Int
    private var base: UnsafeMutableRawPointer?
    /// The first byte that is not in use. Before the first use it equals `end`, an address that is
    /// never read.
    var top = Self.unmapped
    private(set) var end = Self.unmapped
    /// The bytes from the start that were open at some time.
    private var touched = 0

    private static var unmapped: UnsafeMutableRawPointer {
        @inline(__always) get { UnsafeMutableRawPointer(bitPattern: 1 << 12).unsafelyUnwrapped }
    }

    init(capacity: Int, step: Int) {
        assert(step.isMultiple(of: Int(getpagesize())), "memory is given back in pages")
        self.capacity = capacity
        self.step = step
    }

    /// Memory without a value, or nil when the region has no room for it.
    @inline(__always)
    mutating func take(_ size: Int) -> UnsafeMutableRawPointer? {
        let start = top
        // Without memory even an empty request goes on, so that `top` always lies in the region.
        guard size < end - start else { return extend(size) }
        top = start + size
        return start
    }

    /// Memory without a value, or nil when that takes a call of `take`.
    @inline(__always)
    mutating func takeOpen(_ size: Int) -> UnsafeMutableRawPointer? {
        let start = top
        guard size < end - start else { return nil }
        top = start + size
        return start
    }

    @inline(__always)
    func isOpen(upTo address: UnsafeMutableRawPointer) -> Bool { address <= end }

    var extent: Int {
        @inline(__always) get { base.map { end - $0 } ?? 0 }
    }

    var isExtended: Bool {
        @inline(__always) get { extent > step }
    }

    @inline(never)
    private mutating func extend(_ size: Int) -> UnsafeMutableRawPointer? {
        if base == nil {
            let flags = MAP_ANON | MAP_PRIVATE | MAP_NORESERVE
            guard let start = mmap(nil, capacity, PROT_READ | PROT_WRITE, flags, -1, 0), start != MAP_FAILED
            else { return nil }
            base = start
            top = start
            end = start
        }
        let start = top
        guard let base, size <= base + capacity - start else { return nil }
        let used = start - base + size
        let old = extent
        let new = min((used + step - 1) / step * step, capacity)
        if old < min(new, touched) {
            // Tells the system that memory which `trim` gave back counts as used again.
            madvise(base + old, min(new, touched) - old, MADV_FREE_REUSE)
        }
        touched = max(touched, new)
        end = base + new
        top = start + size
        return start
    }

    @inline(never)
    mutating func trim() {
        guard let base else { return }
        let kept = max(step, (top - base + step - 1) / step * step)
        guard base + kept < end else { return }
        madvise(base + kept, end - (base + kept), MADV_FREE_REUSABLE)
        self.end = base + kept
    }

    func unmap() {
        if let base { munmap(base, capacity) }
    }
}
