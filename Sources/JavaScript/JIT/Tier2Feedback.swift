/// Weak reference box for a `JSBytecode` observed at a call or construct site.
///
/// `JSBytecode` instances can form call cycles (recursion, mutual recursion, closures). Holding a
/// weak reference prevents retain cycles and guarantees the pointer can never dangle if a
/// dynamically compiled callee is later deallocated.
final class JSWeakBytecodeBox {
    weak var code: JSBytecode?

    init(_ code: JSBytecode) {
        self.code = code
    }
}

/// Speculative callee feedback state for one call or construct bytecode site.
///
/// Transitions monotonically: `.uninitialized -> .monomorphic(...) -> .megamorphic`.
enum JSTier2CalleeState {
    case uninitialized
    case monomorphic(callee: JSWeakBytecodeBox, callCount: UInt32)
    case megamorphic

    /// The observed monomorphic callee bytecode, or `nil` if uninitialized, megamorphic, or
    /// previously deallocated.
    var monomorphicCode: JSBytecode? {
        guard case .monomorphic(let box, _) = self else { return nil }
        return box.code
    }
}

/// Observed runtime value-type bitmask at an arithmetic, comparison, element, or branch site.
struct JSTier2TypeMask: OptionSet, Sendable, Hashable {
    let rawValue: UInt8

    init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    static let int32 = JSTier2TypeMask(rawValue: 1 << 0)
    static let float64 = JSTier2TypeMask(rawValue: 1 << 1)
    static let bool = JSTier2TypeMask(rawValue: 1 << 2)
    static let string = JSTier2TypeMask(rawValue: 1 << 3)
    static let object = JSTier2TypeMask(rawValue: 1 << 4)
    /// `undefined`, `null`, `symbol`, or `bigint`.
    static let other = JSTier2TypeMask(rawValue: 1 << 5)

    static let number: JSTier2TypeMask = [.int32, .float64]

    /// Classifies a JavaScript number into `.int32` (exact signed 32-bit integer excluding `-0.0`)
    /// or `.float64`.
    @inline(__always)
    static func classifyNumber(_ value: Double) -> JSTier2TypeMask {
        if Int32(exactly: value) != nil, value.bitPattern != (-0.0 as Double).bitPattern {
            return .int32
        }
        return .float64
    }

    /// Classifies a `JSValue` into its single observed type bit.
    @inline(__always)
    static func classify(_ value: JSValue) -> JSTier2TypeMask {
        switch value {
        case .number(let n): return classifyNumber(n)
        case .boolean: return .bool
        case .string: return .string
        case .object: return .object
        case .undefined, .null, .bigInt, .symbol: return .other
        }
    }

    /// Classifies a live `JSValue` register slot without copying or retaining heap values.
    @inline(__always)
    static func classify(_ ptr: UnsafePointer<JSValue>) -> JSTier2TypeMask {
        let words = ptr.words.pointee
        switch words.tag {
        case JSValueWords.numberTag:
            return classifyNumber(words.payload)
        case JSValueWords.booleanTag:
            return .bool
        case JSValueWords.stringTag:
            return .string
        case JSValueWords.objectTag:
            return .object
        default:
            return .other
        }
    }
}

/// Observed receiver element kind at an element-access (`getElement`/`setElement`/`getLength`) site.
///
/// Forms a monotonic lattice: `.uninitialized -> { .denseArray | .typedArray | .string } -> .generic`.
enum JSTier2ElementKind: UInt8, Sendable, Equatable {
    case uninitialized = 0
    case denseArray = 1
    case typedArray = 2
    case string = 3
    case generic = 4

    /// Monotonically merges `self` with a newly observed element kind.
    @inline(__always)
    func merged(with observed: JSTier2ElementKind) -> JSTier2ElementKind {
        if self == .uninitialized { return observed }
        if observed == .uninitialized || self == observed { return self }
        return .generic
    }

    /// Classifies a receiver `JSValue` into its element kind.
    @inline(__always)
    static func classify(_ value: JSValue) -> JSTier2ElementKind {
        switch value {
        case .string:
            return .string
        case .object(let object):
            return classifyObject(object)
        default:
            return .generic
        }
    }

    /// Classifies a live receiver `JSValue` register slot without copying or retaining heap values.
    @inline(__always)
    static func classify(_ ptr: UnsafePointer<JSValue>) -> JSTier2ElementKind {
        let tag = ptr.words.pointee.tag
        if tag == JSValueWords.stringTag { return .string }
        guard tag == JSValueWords.objectTag else { return .generic }
        return ptr.knownObject._withUnsafeGuaranteedRef { classifyObject($0) }
    }

    @inline(__always)
    private static func classifyObject(_ object: JSObject) -> JSTier2ElementKind {
        guard !object.isProxy else { return .generic }
        switch object.kind {
        case .array:
            return object.elements.isComplete ? .denseArray : .generic
        case .typedArray:
            return .typedArray
        default:
            return .generic
        }
    }
}

/// Lazily allocated per-function profiling feedback for the Tier-2 optimizing JIT.
///
/// Cold functions leave `JSBytecode.tier2Feedback == nil` and pay zero memory cost. When enabled,
/// flat byte arrays index directly by bytecode word for O(1) type/element recording while call
/// sites live in a compact sparse map.
final class JSTier2Feedback {
    private weak var ownerCode: JSBytecode?
    let wordCount: Int
    private var typeMasks: [UInt8]
    private var elementKinds: [UInt8]
    /// Per-word observed `JSTypedElementKind` (`0` = uninitialized, `1...12` = kind index + 1, `255` = polymorphic).
    private var typedArrayKinds: [UInt8]
    private var calleeSites: [Int: JSTier2CalleeState] = [:]
    private var forwardingCallSites: Set<Int> = []
    /// Number of warmup profiling bursts executed for this function.
    var profileSamples: UInt16 = 0
    /// Set to `true` when Tier-2 compilation permanently declines this function (e.g. unsupported IR).
    var tier2Disabled: Bool = false
    /// Stashed Tier-1 `jitEntry` while `jitTier2Entry` is active (so Tier-1 callers hand off to Tier-2,
    /// while mid-function resumes and post-deopt fallbacks still use the existing Tier-1 code).
    var savedTier1Entry: UnsafeRawPointer? = nil
    /// Keeps every `JSJITCodePool` owning Tier-2 (and stashed Tier-1) machine code alive for the
    /// lifetime of this `JSBytecode` when a `JSProgramNode` is reused across multiple `JSContext`s.
    var retainedCodePools: [JSJITCodePool] = []

    private static let allTypedKinds: [JSTypedElementKind] = JSTypedElementKind.allCases

    init(for code: JSBytecode) {
        self.ownerCode = code
        self.wordCount = code.wordCount
        self.typeMasks = [UInt8](repeating: 0, count: code.wordCount)
        self.elementKinds = [UInt8](repeating: 0, count: code.wordCount)
        self.typedArrayKinds = [UInt8](repeating: 0, count: code.wordCount)
    }

    // MARK: Callee feedback

    /// Records an observed JS bytecode callee at call/construct bytecode word `word`.
    func recordCallee(at word: Int, code calleeCode: JSBytecode) {
        guard word >= 0, word < wordCount else { return }
        switch calleeSites[word] {
        case nil, .uninitialized:
            calleeSites[word] = .monomorphic(callee: JSWeakBytecodeBox(calleeCode), callCount: 1)
        case .monomorphic(let box, let count):
            if let existing = box.code, existing === calleeCode {
                let bumped = count == UInt32.max ? UInt32.max : count &+ 1
                calleeSites[word] = .monomorphic(callee: box, callCount: bumped)
            } else {
                calleeSites[word] = .megamorphic
            }
        case .megamorphic:
            break
        }
    }

    /// Marks call/construct site `word` as having observed a native, proxy, or non-bytecode callee.
    func recordNonBytecodeCall(at word: Int) {
        guard word >= 0, word < wordCount else { return }
        calleeSites[word] = .megamorphic
    }

    /// Inspects a live function register at call/construct site `word` and records its callee state.
    func recordCallTarget(at word: Int, function ptr: UnsafePointer<JSValue>) {
        guard word >= 0, word < wordCount else { return }
        guard ptr.words.pointee.tag == JSValueWords.objectTag else {
            recordNonBytecodeCall(at: word)
            return
        }
        let targetCode: JSBytecode? = ptr.knownObject._withUnsafeGuaranteedRef { object in
            object.codeToEnter?.takeUnretainedValue()
        }
        if let targetCode {
            recordCallee(at: word, code: targetCode)
        } else {
            recordNonBytecodeCall(at: word)
        }
    }

    /// Returns the full callee feedback state at bytecode word `word`.
    func calleeState(at word: Int) -> JSTier2CalleeState {
        calleeSites[word] ?? .uninitialized
    }

    /// Returns the monomorphic callee `JSBytecode` at `word`, or `nil` if uninitialized,
    /// megamorphic, or deallocated.
    func monomorphicCallee(at word: Int) -> JSBytecode? {
        calleeSites[word]?.monomorphicCode
    }

    // MARK: Value type feedback

    /// Merges `mask` into the observed type bitmask at bytecode word `word`.
    @inline(__always)
    func recordType(at word: Int, mask: JSTier2TypeMask) {
        guard word >= 0, word < wordCount else { return }
        typeMasks[word] |= mask.rawValue
    }

    /// Records the observed runtime type of `value` at bytecode word `word`.
    @inline(__always)
    func recordType(at word: Int, value: JSValue) {
        recordType(at: word, mask: JSTier2TypeMask.classify(value))
    }

    /// Records the observed runtime type of the value at `ptr` without retaining heap objects.
    @inline(__always)
    func recordType(at word: Int, value ptr: UnsafePointer<JSValue>) {
        recordType(at: word, mask: JSTier2TypeMask.classify(ptr))
    }

    /// Returns the accumulated observed type bitmask at bytecode word `word`.
    @inline(__always)
    func observedTypes(at word: Int) -> JSTier2TypeMask {
        guard word >= 0, word < wordCount else { return [] }
        return JSTier2TypeMask(rawValue: typeMasks[word])
    }

    // MARK: Element kind feedback

    /// Merges `kind` into the observed element kind at bytecode word `word`.
    @inline(__always)
    func recordElementKind(at word: Int, kind: JSTier2ElementKind) {
        guard word >= 0, word < wordCount else { return }
        let current = JSTier2ElementKind(rawValue: elementKinds[word]) ?? .generic
        elementKinds[word] = current.merged(with: kind).rawValue
    }

    /// Records the observed element kind of `receiver` at bytecode word `word`.
    @inline(__always)
    func recordElementKind(at word: Int, receiver: JSValue) {
        recordElementKind(at: word, kind: JSTier2ElementKind.classify(receiver))
        if case .object(let object) = receiver, !object.isProxy, let ta = object.typedArray {
            recordTypedArrayKind(at: word, kind: ta.elementKind)
        }
    }

    /// Records the observed element kind of the receiver at `ptr` without retaining heap objects.
    @inline(__always)
    func recordElementKind(at word: Int, receiver ptr: UnsafePointer<JSValue>) {
        let kind = JSTier2ElementKind.classify(ptr)
        recordElementKind(at: word, kind: kind)
        if kind == .typedArray, ptr.words.pointee.tag == JSValueWords.objectTag {
            let taKind: JSTypedElementKind? = ptr.knownObject._withUnsafeGuaranteedRef {
                $0.typedArray?.elementKind
            }
            if let taKind {
                recordTypedArrayKind(at: word, kind: taKind)
            }
        }
    }

    /// Records an observed `JSTypedElementKind` at element/length site `word`.
    @inline(__always)
    func recordTypedArrayKind(at word: Int, kind: JSTypedElementKind) {
        guard word >= 0, word < wordCount else { return }
        guard let idx = Self.allTypedKinds.firstIndex(of: kind) else { return }
        let encoded = UInt8(idx + 1)
        let current = typedArrayKinds[word]
        if current == 0 {
            typedArrayKinds[word] = encoded
        } else if current != encoded {
            typedArrayKinds[word] = 255
        }
    }

    /// Returns the monomorphic `JSTypedElementKind` observed at `word`, or `nil`.
    func observedTypedArrayKind(at word: Int) -> JSTypedElementKind? {
        guard word >= 0, word < wordCount else { return nil }
        let raw = typedArrayKinds[word]
        guard raw >= 1 && Int(raw) <= Self.allTypedKinds.count else { return nil }
        return Self.allTypedKinds[Int(raw) - 1]
    }

    /// Marks `word` as a forwarding `Function.prototype.call` invocation site.
    func recordForwardingCall(at word: Int) {
        guard word >= 0, word < wordCount else { return }
        forwardingCallSites.insert(word)
    }

    func isForwardingCall(at word: Int) -> Bool {
        forwardingCallSites.contains(word)
    }

    /// Returns the observed element kind at bytecode word `word`.
    @inline(__always)
    func observedElementKind(at word: Int) -> JSTier2ElementKind {
        guard word >= 0, word < wordCount else { return .uninitialized }
        return JSTier2ElementKind(rawValue: elementKinds[word]) ?? .generic
    }

    // MARK: Property IC inspection helpers for Tier-2 IR lowering

    /// Returns monomorphic own-data read cache feedback for read-cache slot `index`, or `nil` if
    /// uninitialized or polymorphic.
    func monomorphicReadCache(at index: Int) -> (shapeID: UInt32, slot: Int, isOwn: Bool)? {
        guard let code = ownerCode, index >= 0, index < code.readCaches.count else { return nil }
        let cache = code.readCaches.start[index]
        guard cache.ownShape != .max, !cache.hasEntries else { return nil }
        return (shapeID: cache.ownShape, slot: Int(cache.ownSlot), isOwn: true)
    }

    /// Returns monomorphic own-data overwrite cache feedback for write-cache slot `index`, or `nil`
    /// if uninitialized or polymorphic.
    func monomorphicWriteCache(at index: Int) -> (beforeShapeID: UInt32, afterShapeID: UInt32, slot: Int)? {
        guard let code = ownerCode, index >= 0, index < code.writeCaches.count else { return nil }
        let cache = code.writeCaches.start[index]
        guard cache.ownShape != .max, !cache.hasEntries else { return nil }
        return (beforeShapeID: cache.ownShape, afterShapeID: cache.ownShape, slot: Int(cache.ownSlot))
    }

    /// Clears all collected feedback while preserving backing storage capacity.
    func reset() {
        for i in 0..<typeMasks.count { typeMasks[i] = 0 }
        for i in 0..<elementKinds.count { elementKinds[i] = 0 }
        for i in 0..<typedArrayKinds.count { typedArrayKinds[i] = 0 }
        calleeSites.removeAll(keepingCapacity: true)
        forwardingCallSites.removeAll(keepingCapacity: true)
        profileSamples = 0
        tier2Disabled = false
    }
}

// MARK: - Tier2IRFeedback Conformance

extension JSTier2Feedback: Tier2IRFeedback {
    /// Adapts `JSTier2Feedback` observations into the SSA IR builder's `IRTypeMask`.
    /// Marked `@_disfavoredOverload` so concrete `JSTier2Feedback.observedTypes(at:)` callers
    /// continue resolving to `JSTier2TypeMask` without ambiguity.
    @_disfavoredOverload
    func observedTypes(at word: Int) -> IRTypeMask {
        guard word >= 0, word < wordCount else { return [] }
        let elemKind = observedElementKind(at: word)
        if elemKind != .uninitialized {
            switch elemKind {
            case .denseArray: return .denseArray
            case .typedArray: return .typedArray
            case .string: return .string
            case .generic: return .any
            case .uninitialized: break
            }
        }
        let raw = JSTier2TypeMask(rawValue: typeMasks[word])
        var out: IRTypeMask = []
        if raw.contains(.int32) { out.insert(.int32) }
        if raw.contains(.float64) { out.insert(.float64) }
        if raw.contains(.bool) { out.insert(.bool) }
        if raw.contains(.string) { out.insert(.string) }
        if raw.contains(.object) { out.insert(.object) }
        if raw.contains(.other) { out.formUnion([.nullish, .other]) }
        return out
    }

    func calleeFeedback(for code: JSBytecode) -> (any Tier2IRFeedback)? {
        code.tier2Feedback
    }
}

// MARK: - Lightweight Tier-1 Slow-Path / Warmup Collection Helpers

/// Records callee feedback when a call or construct instruction enters `targetFrame` from
/// `callerFrame` at `callPC`. Kept `@inline(never)` so cold/Tier-1 fast paths pay zero code size.
@inline(never)
func jsJITRecordCallFeedback(
    callerFrame: JSFramePointer,
    callPC: UnsafePointer<Int32>,
    targetFrame: JSFramePointer
) {
    callerFrame.pointee.code._withUnsafeGuaranteedRef { callerCode in
        let word = callPC - UnsafePointer(callerCode.words)
        let calleeCode = targetFrame.pointee.code.takeUnretainedValue()
        callerCode.ensureTier2Feedback().recordCallee(at: word, code: calleeCode)
    }
}

/// Marks a call site in `callerFrame` at `callPC` as megamorphic after a direct native call.
@inline(never)
func jsJITRecordNonBytecodeCallFeedback(
    callerFrame: JSFramePointer,
    callPC: UnsafePointer<Int32>
) {
    callerFrame.pointee.code._withUnsafeGuaranteedRef { callerCode in
        let word = callPC - UnsafePointer(callerCode.words)
        callerCode.ensureTier2Feedback().recordNonBytecodeCall(at: word)
    }
}

/// Lightweight warmup/slow-path observer that records operand type masks and element kinds for
/// the instruction at `(frame, pc)`. Intended to be called only when Tier-2 profiling is active.
@inline(never)
func jsJITRecordInstructionFeedback(
    frame: JSFramePointer,
    pc: UnsafePointer<Int32>
) {
    frame.pointee.code._withUnsafeGuaranteedRef { code in
        let word = pc - UnsafePointer(code.words)
        guard word >= 0, word < code.wordCount else { return }
        let opcode = unsafeBitCast(UInt8(truncatingIfNeeded: pc.pointee), to: JSOpcode.self)
        let registers = UnsafeMutableRawPointer(frame.pointee.registers)
        let constants = UnsafeRawPointer(code.constants)

        switch opcode {
        // Binary register-register arithmetic and comparisons: operands in pc[2], pc[3].
        case .add, .subtract, .multiply, .divide, .remainder, .power,
            .bitwiseAnd, .bitwiseOr, .bitwiseXor, .leftShift, .rightShift, .unsignedRightShift,
            .less, .greater, .lessOrEqual, .greaterOrEqual,
            .strictlyEqual, .strictlyNotEqual, .looselyEqual, .looselyNotEqual:
            let fb = code.ensureTier2Feedback()
            fb.recordType(at: word, value: UnsafePointer(pc.register(2, registers)))
            fb.recordType(at: word, value: UnsafePointer(pc.register(3, registers)))

        // Binary register-constant arithmetic: lhs register in pc[2], rhs constant in pc[3].
        case .addNumber, .subtractNumber, .multiplyNumber, .divideNumber, .remainderNumber,
            .bitwiseAndNumber, .bitwiseOrNumber, .bitwiseXorNumber,
            .leftShiftNumber, .rightShiftNumber, .unsignedRightShiftNumber:
            let fb = code.ensureTier2Feedback()
            fb.recordType(at: word, value: UnsafePointer(pc.register(2, registers)))
            fb.recordType(at: word, value: pc.constant(3, constants))

        // Unary / in-place numeric updates.
        case .negate, .bitwiseNot, .toNumber, .toNumeric, .not:
            code.ensureTier2Feedback().recordType(at: word, value: UnsafePointer(pc.register(2, registers)))
        case .increment, .decrement:
            code.ensureTier2Feedback().recordType(at: word, value: UnsafePointer(pc.register(1, registers)))
        case .postIncrement, .postDecrement:
            code.ensureTier2Feedback().recordType(at: word, value: UnsafePointer(pc.register(2, registers)))

        // Conditional branches.
        case .jumpIfTrue, .jumpIfFalse, .jumpIfNullish, .jumpIfNotNullish, .jumpIfNotUndefined:
            code.ensureTier2Feedback().recordType(at: word, value: UnsafePointer(pc.register(1, registers)))
        case .jumpIfLess, .jumpIfNotLess, .jumpIfGreater, .jumpIfNotGreater,
            .jumpIfLessOrEqual, .jumpIfNotLessOrEqual, .jumpIfGreaterOrEqual, .jumpIfNotGreaterOrEqual,
            .jumpIfStrictlyEqual, .jumpIfStrictlyNotEqual:
            let fb = code.ensureTier2Feedback()
            fb.recordType(at: word, value: UnsafePointer(pc.register(1, registers)))
            fb.recordType(at: word, value: UnsafePointer(pc.register(2, registers)))
        case .jumpIfLessNumber, .jumpIfNotLessNumber, .jumpIfGreaterNumber, .jumpIfNotGreaterNumber,
            .jumpIfLessOrEqualNumber, .jumpIfNotLessOrEqualNumber,
            .jumpIfGreaterOrEqualNumber, .jumpIfNotGreaterOrEqualNumber,
            .jumpIfStrictlyEqualNumber, .jumpIfStrictlyNotEqualNumber:
            let fb = code.ensureTier2Feedback()
            fb.recordType(at: word, value: UnsafePointer(pc.register(1, registers)))
            fb.recordType(at: word, value: pc.constant(2, constants))

        // Element accesses and length reads.
        case .getElement:
            let fb = code.ensureTier2Feedback()
            fb.recordElementKind(at: word, receiver: UnsafePointer(pc.register(2, registers)))
            fb.recordType(at: word, value: UnsafePointer(pc.register(3, registers)))
        case .setElement:
            let fb = code.ensureTier2Feedback()
            fb.recordElementKind(at: word, receiver: UnsafePointer(pc.register(1, registers)))
            fb.recordType(at: word, value: UnsafePointer(pc.register(2, registers)))
        case .getLength:
            code.ensureTier2Feedback().recordElementKind(
                at: word,
                receiver: UnsafePointer(pc.register(2, registers))
            )

        // Call / construct sites (records target from call window in pc[2]).
        case .call, .callMethod, .construct:
            let window = pc.register(2, registers)
            code.ensureTier2Feedback().recordCallTarget(at: word, function: UnsafePointer(window))

        case .callNamed:
            let window = pc.register(2, registers)
            let receiver = window + 1
            let fb = code.ensureTier2Feedback()
            if receiver.words.pointee.tag == JSValueWords.stringTag {
                fb.recordType(at: word, mask: .string)
            } else if receiver.isObject {
                let cache = pc.readCache(5, UnsafeMutableRawPointer(code.readCaches.start))
                if let source = JSReadCache.findData(cache, of: receiver.knownObject), source.isObject {
                    let propName = code.names[pc[4]].pointee.text.text
                    if propName == "call",
                        source.knownObject._withUnsafeGuaranteedRef({ $0.asFunction?.forwarding == .call })
                    {
                        fb.recordCallTarget(at: word, function: UnsafePointer(receiver))
                        fb.recordForwardingCall(at: word)
                    } else {
                        fb.recordCallTarget(at: word, function: UnsafePointer(source))
                    }
                }
            }

        case .getNamed:
            let receiver = pc.register(2, registers)
            if receiver.isObject {
                let cache = pc.readCache(4, UnsafeMutableRawPointer(code.readCaches.start))
                if let hit = JSReadCache.findEntry(cache, of: receiver.knownObject), hit.kind == .getter {
                    let getter = hit.holder._withUnsafeGuaranteedRef { $0.cachedStorage(at: hit.slot) }
                    if getter.isObject {
                        code.ensureTier2Feedback().recordCallTarget(at: word, function: UnsafePointer(getter))
                    }
                }
            }

        default:
            break
        }
    }
}
