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

/// Built-in `Math.*` intrinsic recognized at a monomorphic `callNamed` site.
enum IRMathIntrinsic: UInt8, Equatable, Hashable, Sendable, CustomStringConvertible {
    case sqrt
    case abs
    case floor
    case ceil
    case trunc
    case fround
    case round
    case sign
    case clz32
    case imul
    case min2
    case max2
    case min3
    case max3
    case sin
    case cos
    case log
    case log2
    case exp
    case cbrt
    case hypot2
    case pow2

    var description: String {
        switch self {
        case .sqrt: "sqrt"
        case .abs: "abs"
        case .floor: "floor"
        case .ceil: "ceil"
        case .trunc: "trunc"
        case .fround: "fround"
        case .round: "round"
        case .sign: "sign"
        case .clz32: "clz32"
        case .imul: "imul"
        case .min2, .min3: "min"
        case .max2, .max3: "max"
        case .sin: "sin"
        case .cos: "cos"
        case .log: "log"
        case .log2: "log2"
        case .exp: "exp"
        case .cbrt: "cbrt"
        case .hypot2: "hypot"
        case .pow2: "pow"
        }
    }

    static func match(name: String, argCount: Int) -> IRMathIntrinsic? {
        switch (name, argCount) {
        case ("sqrt", 1): return .sqrt
        case ("abs", 1): return .abs
        case ("floor", 1): return .floor
        case ("ceil", 1): return .ceil
        case ("trunc", 1): return .trunc
        case ("fround", 1): return .fround
        case ("round", 1): return .round
        case ("sign", 1): return .sign
        case ("clz32", 1): return .clz32
        case ("sin", 1): return .sin
        case ("cos", 1): return .cos
        case ("log", 1): return .log
        case ("log2", 1): return .log2
        case ("exp", 1): return .exp
        case ("cbrt", 1): return .cbrt
        case ("imul", 2): return .imul
        case ("min", 2): return .min2
        case ("max", 2): return .max2
        case ("min", 3): return .min3
        case ("max", 3): return .max3
        case ("hypot", 2): return .hypot2
        case ("pow", 2): return .pow2
        default: return nil
        }
    }
}

/// Lazily allocated per-function profiling feedback for the Tier-2 optimizing JIT.
///
/// Cold functions leave `JSBytecode.tier2Feedback == nil` and pay zero memory cost. When enabled,
/// flat byte arrays index directly by bytecode word for O(1) type/element recording while call
/// sites live in a compact sparse map.
///
/// Uses `unowned(unsafe)` rather than `weak` for `ownerCode` so attaching feedback never forces
/// Swift's runtime to allocate a weak-reference side table on `JSBytecode` (which would slow down
/// every `swift_retain`/`swift_release` on that `JSBytecode` in the interpreter).
final class JSTier2Feedback {
    private enum TransientCalleeState {
        case monomorphic(callee: JSBytecode, callCount: UInt32)
        case megamorphic
    }

    private enum TransientPolyCalleeState {
        case entries([(shapeID: UInt32, protoShapeID: UInt32, callee: JSBytecode)])
        case megamorphic
    }

    private unowned(unsafe) let ownerCode: JSBytecode
    let wordCount: Int
    private var typeMasks: [UInt8]
    private var elementKinds: [UInt8]
    /// Per-word observed `JSTypedElementKind` (`0` = uninitialized, `1...12` = kind index + 1, `255` = polymorphic).
    private var typedArrayKinds: [UInt8]
    private var calleeSites: [Int: JSTier2CalleeState] = [:]
    /// Short-lived strong callee observations collected during a synchronous `profileTier2Burst`
    /// and cleared immediately after `compileForTier2JIT` so runtime profiling never attaches a
    /// Swift weak-reference side table to `JSBytecode`.
    private var transientCalleeSites: [Int: TransientCalleeState] = [:]
    /// Short-lived polymorphic `(receiverShapeID, callee)` observations at `callNamed` sites.
    private var transientPolyCalleeSites: [Int: TransientPolyCalleeState] = [:]
    private var forwardingCallSites: Set<Int> = []
    /// Per-word observed monomorphic `Math.*` intrinsic (`directPtr == 0` means megamorphic).
    private var mathSites: [Int: (intrinsic: IRMathIntrinsic, directPtr: UInt64)] = [:]
    /// Per-word observed monomorphic `Array.prototype.push` (1-arg) / `pop` (0-arg) (`directPtr == 0` = megamorphic).
    private var arrayDirectSites: [Int: (isPush: Bool, directPtr: UInt64)] = [:]
    /// Snapshot of `Array.prototype` shape & intact `push`/`pop` direct pointers populated at compile time.
    var arrayPrototypeShapeID: UInt32 = .max
    var arrayPushDirectPtr: UInt64 = 0
    var arrayPopDirectPtr: UInt64 = 0
    /// Number of warmup profiling bursts executed for this function.
    var profileSamples: UInt16 = 0
    /// Distinct loop backedge words already sampled during mid-loop profiling bursts.
    var profiledBackedgeWords: Set<Int> = []
    /// Whether an entry-point warmup profiling burst has already been collected.
    var profiledEntry: Bool = false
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
        // Never attach a `JSWeakBytecodeBox` (and its Swift weak-reference side table) to a callee
        // that Tier-2 cannot speculatively inline.
        guard calleeCode.isCalledPlainlyOnObjects,
            !calleeCode.entry.isAsync,
            !calleeCode.entry.isGenerator,
            !calleeCode.entry.isAsyncGenerator,
            calleeCode.environment == nil
        else {
            calleeSites[word] = .megamorphic
            return
        }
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

    /// Records a transient strong callee observation during `profileTier2Burst` (avoiding Swift
    /// weak-reference side-table allocation on `calleeCode`). Cleared right after compilation.
    func recordTransientCallee(at word: Int, code calleeCode: JSBytecode) {
        guard word >= 0, word < wordCount else { return }
        let isPlainJS =
            calleeCode.isCalledPlainlyOnObjects && !calleeCode.entry.isAsync
            && !calleeCode.entry.isGenerator && !calleeCode.entry.isAsyncGenerator
        guard isPlainJS else {
            transientCalleeSites[word] = .megamorphic
            return
        }
        switch transientCalleeSites[word] {
        case nil:
            transientCalleeSites[word] = .monomorphic(callee: calleeCode, callCount: 1)
        case .monomorphic(let existing, let count):
            if existing === calleeCode {
                let bumped = count == UInt32.max ? UInt32.max : count &+ 1
                transientCalleeSites[word] = .monomorphic(callee: existing, callCount: bumped)
            } else {
                transientCalleeSites[word] = .megamorphic
            }
        case .megamorphic:
            break
        }
    }

    /// Marks call/construct site `word` as megamorphic in transient burst feedback.
    func recordTransientNonBytecodeCall(at word: Int) {
        guard word >= 0, word < wordCount else { return }
        transientCalleeSites[word] = .megamorphic
    }

    /// Records a transient polymorphic `(receiverShapeID, protoShapeID, callee)` observation at
    /// `callNamed` site `word`. Objects sharing a shape can have different prototypes (e.g.
    /// subclasses with the same own fields), so `protoShapeID` disambiguates them.
    func recordTransientPolyCallee(
        at word: Int,
        shapeID: UInt32,
        protoShapeID: UInt32,
        function ptr: UnsafePointer<JSValue>
    ) {
        guard word >= 0, word < wordCount else { return }
        guard ptr.words.pointee.tag == JSValueWords.objectTag,
            let targetCode = ptr.knownObject._withUnsafeGuaranteedRef({
                $0.codeToEnter?.takeUnretainedValue()
            }),
            targetCode.wordCount <= 250,
            Tier2Optimizer.isInlinableCallee(targetCode)
        else {
            transientPolyCalleeSites[word] = .megamorphic
            return
        }
        switch transientPolyCalleeSites[word] {
        case nil:
            transientPolyCalleeSites[word] = .entries([
                (shapeID: shapeID, protoShapeID: protoShapeID, callee: targetCode)
            ])
        case .entries(var list):
            if let idx = list.firstIndex(where: {
                $0.shapeID == shapeID && $0.protoShapeID == protoShapeID
            }) {
                if list[idx].callee !== targetCode {
                    transientPolyCalleeSites[word] = .megamorphic
                }
            } else if list.count < 4 {
                list.append((shapeID: shapeID, protoShapeID: protoShapeID, callee: targetCode))
                transientPolyCalleeSites[word] = .entries(list)
            } else {
                transientPolyCalleeSites[word] = .megamorphic
            }
        case .megamorphic:
            break
        }
    }

    /// Returns transient polymorphic `(shapeID, protoShapeID, callee)` tuples observed at `word`,
    /// if 2...4 entries.
    func polymorphicCallees(at word: Int) -> [(shapeID: UInt32, protoShapeID: UInt32, callee: JSBytecode)] {
        guard case .entries(let list) = transientPolyCalleeSites[word], list.count >= 2 else {
            return []
        }
        return list
    }

    /// Releases all transient strong callee references recorded during a profiling burst.
    func clearTransientCallees() {
        transientCalleeSites.removeAll(keepingCapacity: false)
        transientPolyCalleeSites.removeAll(keepingCapacity: false)
    }

    /// Inspects a live function register at call/construct site `word` and records its callee state.
    func recordCallTarget(at word: Int, function ptr: UnsafePointer<JSValue>, transient: Bool = false) {
        guard word >= 0, word < wordCount else { return }
        guard ptr.words.pointee.tag == JSValueWords.objectTag else {
            if transient {
                recordTransientNonBytecodeCall(at: word)
            } else {
                recordNonBytecodeCall(at: word)
            }
            return
        }
        let targetCode: JSBytecode? = ptr.knownObject._withUnsafeGuaranteedRef { object in
            object.codeToEnter?.takeUnretainedValue()
        }
        if let targetCode {
            if transient {
                recordTransientCallee(at: word, code: targetCode)
            } else {
                recordCallee(at: word, code: targetCode)
            }
        } else if transient {
            recordTransientNonBytecodeCall(at: word)
        } else {
            recordNonBytecodeCall(at: word)
        }
    }

    /// Returns the full callee feedback state at bytecode word `word`.
    func calleeState(at word: Int) -> JSTier2CalleeState {
        calleeSites[word] ?? .uninitialized
    }

    /// Returns whether any callee feedback (persistent or transient) was recorded at `word`.
    func hasAnyCalleeObservation(at word: Int) -> Bool {
        if let t = transientCalleeSites[word] {
            switch t {
            case .monomorphic, .megamorphic: return true
            }
        }
        if let s = calleeSites[word] {
            if case .uninitialized = s { return false }
            return true
        }
        return false
    }

    /// Returns the monomorphic callee `JSBytecode` at `word`, or `nil` if uninitialized,
    /// megamorphic, or deallocated.
    func monomorphicCallee(at word: Int) -> JSBytecode? {
        if let transient = transientCalleeSites[word] {
            if case .monomorphic(let code, _) = transient { return code }
            return nil
        }
        return calleeSites[word]?.monomorphicCode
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

    /// Records a monomorphic `Math.*` native direct-body intrinsic at `callNamed` site `word`.
    func recordMathIntrinsic(at word: Int, intrinsic: IRMathIntrinsic, directPtr: UInt64) {
        guard word >= 0, word < wordCount, directPtr != 0 else { return }
        if let existing = mathSites[word] {
            if existing.directPtr != directPtr || existing.intrinsic != intrinsic {
                mathSites[word] = (intrinsic, 0)
            }
        } else {
            mathSites[word] = (intrinsic, directPtr)
        }
    }

    func monomorphicMathIntrinsic(at word: Int) -> (intrinsic: IRMathIntrinsic, directPtr: UInt64)? {
        guard let entry = mathSites[word], entry.directPtr != 0 else { return nil }
        return entry
    }

    func recordArrayIntrinsic(at word: Int, isPush: Bool, directPtr: UInt64) {
        guard word >= 0, word < wordCount, directPtr != 0 else { return }
        if let existing = arrayDirectSites[word] {
            if existing.directPtr != directPtr || existing.isPush != isPush {
                arrayDirectSites[word] = (isPush, 0)
            }
        } else {
            arrayDirectSites[word] = (isPush, directPtr)
        }
    }

    func monomorphicArrayIntrinsic(
        at word: Int,
        cacheIndex: Int,
        propName: String
    ) -> (isPush: Bool, directPtr: UInt64)? {
        if let entry = arrayDirectSites[word] {
            return entry.directPtr != 0 ? entry : nil
        }
        guard arrayPrototypeShapeID != .max,
            let rc = Self.readEntry(from: ownerCode, at: cacheIndex),
            rc.kind == .data, rc.depth == 1, rc.hop0 == arrayPrototypeShapeID
        else { return nil }
        if propName == "push" && arrayPushDirectPtr != 0 {
            return (isPush: true, directPtr: arrayPushDirectPtr)
        }
        if propName == "pop" && arrayPopDirectPtr != 0 {
            return (isPush: false, directPtr: arrayPopDirectPtr)
        }
        return nil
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
        let code = ownerCode
        guard index >= 0, index < code.readCaches.count else { return nil }
        let cache = code.readCaches.start[index]
        guard cache.ownShape != .max, !cache.hasEntries else { return nil }
        return (shapeID: cache.ownShape, slot: Int(cache.ownSlot), isOwn: true)
    }

    /// Returns a monomorphic read-cache entry (own data, prototype data, own/prototype getter, or
    /// absent property) for read-cache slot `index`, or `nil` if uninitialized or polymorphic.
    func monomorphicReadEntry(at index: Int) -> IRReadCacheEntry? {
        Self.readEntry(from: ownerCode, at: index)
    }

    /// Returns a monomorphic setter entry (own or prototype) for write-cache slot `index`, or `nil`.
    /// The returned entry's `slot` points directly at the setter slot (`entry.slot + 1`).
    func monomorphicSetterEntry(at index: Int) -> IRReadCacheEntry? {
        Self.setterEntry(from: ownerCode, at: index)
    }

    /// Returns monomorphic own-data overwrite cache feedback for write-cache slot `index`, or `nil`
    /// if uninitialized or polymorphic.
    func monomorphicWriteCache(at index: Int) -> (beforeShapeID: UInt32, afterShapeID: UInt32, slot: Int)? {
        let code = ownerCode
        guard index >= 0, index < code.writeCaches.count else { return nil }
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
        transientCalleeSites.removeAll(keepingCapacity: false)
        transientPolyCalleeSites.removeAll(keepingCapacity: false)
        forwardingCallSites.removeAll(keepingCapacity: true)
        mathSites.removeAll(keepingCapacity: true)
        arrayDirectSites.removeAll(keepingCapacity: true)
        profileSamples = 0
        profiledBackedgeWords.removeAll(keepingCapacity: true)
        profiledEntry = false
        tier2Disabled = false
    }
}

// MARK: - Lightweight Read-Only Cache View for Unprofiled Inlined Callees

/// Exposes already-warmed `JSReadCache` and `JSWriteCache` slots on an inlined callee `JSBytecode`
/// even before the callee itself allocates a full `JSTier2Feedback` object.
struct JSReadOnlyCacheFeedback: Tier2IRFeedback {
    private unowned(unsafe) let code: JSBytecode

    init(code: JSBytecode) {
        self.code = code
    }

    func monomorphicCallee(at word: Int) -> JSBytecode? { nil }
    func observedTypes(at word: Int) -> IRTypeMask { [] }

    func monomorphicReadCache(at index: Int) -> (shapeID: UInt32, slot: Int, isOwn: Bool)? {
        guard index >= 0, index < code.readCaches.count else { return nil }
        let cache = code.readCaches.start[index]
        guard cache.ownShape != .max, !cache.hasEntries else { return nil }
        return (shapeID: cache.ownShape, slot: Int(cache.ownSlot), isOwn: true)
    }

    func monomorphicReadEntry(at index: Int) -> IRReadCacheEntry? {
        JSTier2Feedback.readEntry(from: code, at: index)
    }

    func polymorphicReadEntries(at index: Int) -> [IRReadCacheEntry] {
        JSTier2Feedback.readEntries(from: code, at: index)
    }

    func monomorphicSetterEntry(at index: Int) -> IRReadCacheEntry? {
        JSTier2Feedback.setterEntry(from: code, at: index)
    }

    func monomorphicWriteCache(at index: Int) -> (
        beforeShapeID: UInt32, afterShapeID: UInt32, slot: Int
    )? {
        guard index >= 0, index < code.writeCaches.count else { return nil }
        let cache = code.writeCaches.start[index]
        guard cache.ownShape != .max, !cache.hasEntries else { return nil }
        return (beforeShapeID: cache.ownShape, afterShapeID: cache.ownShape, slot: Int(cache.ownSlot))
    }

    func calleeFeedback(for nestedCode: JSBytecode) -> (any Tier2IRFeedback)? {
        nestedCode.tier2Feedback ?? JSReadOnlyCacheFeedback(code: nestedCode)
    }
}

// MARK: - Tier2IRFeedback Conformance

extension JSTier2Feedback {
    static func readEntry(from code: JSBytecode, at index: Int) -> IRReadCacheEntry? {
        guard index >= 0, index < code.readCaches.count else { return nil }
        let cachePtr = code.readCaches.start + index
        let cache = cachePtr.pointee
        if cache.ownShape != .max && !cache.hasEntries {
            return IRReadCacheEntry(
                receiverShapeID: cache.ownShape,
                slot: Int(cache.ownSlot),
                depth: 0,
                hop0: 0,
                hop1: 0,
                hop2: 0,
                hop3: 0,
                hop4: 0,
                kind: .data
            )
        }
        guard cache.ownShape == .max, cache.hasEntries, !cache.hasMore else { return nil }
        let entry = UnsafeRawPointer(cachePtr).load(
            fromByteOffset: JSReadCache.jitFirstOffset,
            as: JSReadEntry.self
        )
        guard entry.receiver != .max, entry.depth <= 5 else { return nil }
        let irKind: IRReadEntryKind
        switch entry.kind {
        case .data: irKind = .data
        case .getter: irKind = .getter
        case .absent: irKind = .absent
        case .none: return nil
        }
        return IRReadCacheEntry(
            receiverShapeID: entry.receiver,
            slot: Int(entry.slot),
            depth: entry.depth,
            hop0: entry.hops.0,
            hop1: entry.hops.1,
            hop2: entry.hops.2,
            hop3: entry.hops.3,
            hop4: entry.hops.4,
            kind: irKind
        )
    }

    static func readEntries(from code: JSBytecode, at index: Int) -> [IRReadCacheEntry] {
        guard index >= 0, index < code.readCaches.count else { return [] }
        let cache = code.readCaches.start[index]
        let (overflow, overflowed) = cache.snapshotOverflowEntries()
        guard !overflowed else { return [] }
        var result: [IRReadCacheEntry] = []
        result.reserveCapacity(1 + overflow.count)
        if cache.ownShape != .max {
            result.append(
                IRReadCacheEntry(
                    receiverShapeID: cache.ownShape,
                    slot: Int(cache.ownSlot),
                    depth: 0,
                    hop0: 0,
                    hop1: 0,
                    hop2: 0,
                    hop3: 0,
                    hop4: 0,
                    kind: .data
                )
            )
        }
        for entry in overflow {
            guard entry.receiver != .max, entry.depth <= 5 else { return [] }
            let irKind: IRReadEntryKind
            switch entry.kind {
            case .data: irKind = .data
            case .getter: irKind = .getter
            case .absent: irKind = .absent
            case .none: return []
            }
            result.append(
                IRReadCacheEntry(
                    receiverShapeID: entry.receiver,
                    slot: Int(entry.slot),
                    depth: entry.depth,
                    hop0: entry.hops.0,
                    hop1: entry.hops.1,
                    hop2: entry.hops.2,
                    hop3: entry.hops.3,
                    hop4: entry.hops.4,
                    kind: irKind
                )
            )
        }
        guard result.count <= 4 else { return [] }
        return result
    }

    static func setterEntry(from code: JSBytecode, at index: Int) -> IRReadCacheEntry? {
        guard index >= 0, index < code.writeCaches.count else { return nil }
        let cachePtr = code.writeCaches.start + index
        let cache = cachePtr.pointee
        guard cache.ownShape == .max, cache.hasEntries, !cache.hasMore else { return nil }
        let entry = UnsafeRawPointer(cachePtr).load(
            fromByteOffset: JSWriteCache.jitFirstOffset,
            as: JSWriteEntry.self
        )
        guard entry.receiver != .max, entry.kind == .setter, entry.depth <= 5 else { return nil }
        return IRReadCacheEntry(
            receiverShapeID: entry.receiver,
            slot: Int(entry.slot) + 1,
            depth: entry.depth,
            hop0: entry.hops.0,
            hop1: entry.hops.1,
            hop2: entry.hops.2,
            hop3: entry.hops.3,
            hop4: entry.hops.4,
            kind: .getter
        )
    }
}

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
        code.tier2Feedback ?? JSReadOnlyCacheFeedback(code: code)
    }

    func polymorphicReadEntries(at index: Int) -> [IRReadCacheEntry] {
        JSTier2Feedback.readEntries(from: ownerCode, at: index)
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
    pc: UnsafePointer<Int32>,
    isProfileBurst: Bool = false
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
            let lhsPtr = UnsafePointer(pc.register(2, registers))
            let rhsPtr = UnsafePointer(pc.register(3, registers))
            fb.recordType(at: word, value: lhsPtr)
            fb.recordType(at: word, value: rhsPtr)
            if opcode == .add || opcode == .subtract || opcode == .multiply,
                lhsPtr.words.pointee.tag == JSValueWords.numberTag,
                rhsPtr.words.pointee.tag == JSValueWords.numberTag
            {
                let a = lhsPtr.words.pointee.payload
                let b = rhsPtr.words.pointee.payload
                let res: Double =
                    switch opcode {
                    case .add: a + b
                    case .subtract: a - b
                    default: a * b
                    }
                if JSTier2TypeMask.classifyNumber(res) == .float64 {
                    fb.recordType(at: word, mask: .float64)
                }
            }

        // Binary register-constant arithmetic: lhs register in pc[2], rhs constant in pc[3].
        case .addNumber, .subtractNumber, .multiplyNumber, .divideNumber, .remainderNumber,
            .bitwiseAndNumber, .bitwiseOrNumber, .bitwiseXorNumber,
            .leftShiftNumber, .rightShiftNumber, .unsignedRightShiftNumber:
            let fb = code.ensureTier2Feedback()
            let lhsPtr = UnsafePointer(pc.register(2, registers))
            let rhsPtr = pc.constant(3, constants)
            fb.recordType(at: word, value: lhsPtr)
            fb.recordType(at: word, value: rhsPtr)
            if opcode == .addNumber || opcode == .subtractNumber || opcode == .multiplyNumber,
                lhsPtr.words.pointee.tag == JSValueWords.numberTag,
                rhsPtr.words.pointee.tag == JSValueWords.numberTag
            {
                let a = lhsPtr.words.pointee.payload
                let b = rhsPtr.words.pointee.payload
                let res: Double =
                    switch opcode {
                    case .addNumber: a + b
                    case .subtractNumber: a - b
                    default: a * b
                    }
                if JSTier2TypeMask.classifyNumber(res) == .float64 {
                    fb.recordType(at: word, mask: .float64)
                }
            }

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

        case .getIterator, .iteratorNext, .iteratorValue:
            code.ensureTier2Feedback().recordElementKind(
                at: word,
                receiver: UnsafePointer(pc.register(2, registers))
            )

        // Call / construct sites (records target from call window in pc[2]).
        case .call, .construct:
            guard isProfileBurst else { return }
            let window = pc.register(2, registers)
            code.ensureTier2Feedback().recordCallTarget(
                at: word,
                function: UnsafePointer(window),
                transient: true
            )

        case .callMethod:
            let window = pc.register(2, registers)
            let argc = Int(pc[3])
            let receiver = window + 1
            let fb = code.ensureTier2Feedback()
            if window.isObject, receiver.isObject,
                let (mathKind, directPtr) = window.knownObject._withUnsafeGuaranteedRef({
                    fnObj -> (IRMathIntrinsic, UInt64)? in
                    guard let direct = fnObj.directBody,
                        let nativeName = fnObj.asFunction?.native?.callee.initialName,
                        let kind = IRMathIntrinsic.match(name: nativeName, argCount: argc)
                    else { return nil }
                    let isMathRecv = receiver.knownObject._withUnsafeGuaranteedRef { recvObj in
                        if case .data(.string(let tag))? = recvObj.ownProperty(
                            .symbol(JSWellKnownSymbols.shared.toStringTag)
                        )?.slot {
                            return tag.text == "Math"
                        }
                        return false
                    }
                    return isMathRecv ? (kind, unsafeBitCast(direct, to: UInt64.self)) : nil
                })
            {
                fb.recordMathIntrinsic(at: word, intrinsic: mathKind, directPtr: directPtr)
                if isProfileBurst { fb.recordTransientNonBytecodeCall(at: word) }
            } else if isProfileBurst {
                fb.recordCallTarget(at: word, function: UnsafePointer(window), transient: true)
            }

        case .callNamed:
            let window = pc.register(2, registers)
            let argc = Int(pc[3])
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
                        if isProfileBurst {
                            fb.recordCallTarget(
                                at: word,
                                function: UnsafePointer(receiver),
                                transient: true
                            )
                            fb.recordForwardingCall(at: word)
                        }
                    } else if let mathKind = IRMathIntrinsic.match(name: propName, argCount: argc),
                        let directPtr = source.knownObject._withUnsafeGuaranteedRef({ fnObj -> UInt64? in
                            guard let direct = fnObj.directBody,
                                let nativeName = fnObj.asFunction?.native?.callee.initialName,
                                nativeName == propName
                            else { return nil }
                            let isMathRecv = receiver.knownObject._withUnsafeGuaranteedRef { recvObj in
                                if case .data(.string(let tag))? = recvObj.ownProperty(
                                    .symbol(JSWellKnownSymbols.shared.toStringTag)
                                )?.slot {
                                    return tag.text == "Math"
                                }
                                return false
                            }
                            return isMathRecv ? unsafeBitCast(direct, to: UInt64.self) : nil
                        })
                    {
                        fb.recordMathIntrinsic(at: word, intrinsic: mathKind, directPtr: directPtr)
                        if isProfileBurst { fb.recordTransientNonBytecodeCall(at: word) }
                    } else if (propName == "push" && argc == 1) || (propName == "pop" && argc == 0),
                        receiver.knownObject._withUnsafeGuaranteedRef({ $0.kind == .array }),
                        let directPtr = source.knownObject._withUnsafeGuaranteedRef({ fnObj -> UInt64? in
                            guard let direct = fnObj.directBody else { return nil }
                            let ptr = unsafeBitCast(direct, to: UInt64.self)
                            let expected = unsafeBitCast(
                                propName == "push" ? JSArrayDirect.push : JSArrayDirect.pop,
                                to: UInt64.self
                            )
                            return ptr == expected ? ptr : nil
                        })
                    {
                        fb.recordArrayIntrinsic(
                            at: word,
                            isPush: propName == "push",
                            directPtr: directPtr
                        )
                        if isProfileBurst { fb.recordTransientNonBytecodeCall(at: word) }
                    } else if isProfileBurst {
                        fb.recordCallTarget(at: word, function: UnsafePointer(source), transient: true)
                        let (recvShape, protoShape) = receiver.knownObject._withUnsafeGuaranteedRef {
                            ($0.shapeID, $0.prototype?.shapeID ?? 0)
                        }
                        fb.recordTransientPolyCallee(
                            at: word,
                            shapeID: recvShape,
                            protoShapeID: protoShape,
                            function: UnsafePointer(source)
                        )
                    }
                }
            }

        case .getSuperNamed:
            guard isProfileBurst else { return }
            let base = pc.register(2, registers)
            if base.isObject {
                let cache = pc.readCache(5, UnsafeMutableRawPointer(code.readCaches.start))
                if let hit = JSReadCache.findEntry(cache, of: base.knownObject), hit.kind == .getter {
                    let getter = hit.holder._withUnsafeGuaranteedRef { $0.cachedStorage(at: hit.slot) }
                    if getter.isObject {
                        code.ensureTier2Feedback().recordCallTarget(
                            at: word,
                            function: UnsafePointer(getter),
                            transient: true
                        )
                    }
                }
            }

        case .getNamed:
            guard isProfileBurst else { return }
            let receiver = pc.register(2, registers)
            if receiver.isObject {
                let cache = pc.readCache(4, UnsafeMutableRawPointer(code.readCaches.start))
                if let hit = JSReadCache.findEntry(cache, of: receiver.knownObject), hit.kind == .getter {
                    let getter = hit.holder._withUnsafeGuaranteedRef { $0.cachedStorage(at: hit.slot) }
                    if getter.isObject {
                        code.ensureTier2Feedback().recordCallTarget(
                            at: word,
                            function: UnsafePointer(getter),
                            transient: true
                        )
                    }
                }
            }

        case .setNamed:
            guard isProfileBurst else { return }
            let receiver = pc.register(1, registers)
            if receiver.isObject {
                let cache = pc.writeCache(4, UnsafeMutableRawPointer(code.writeCaches.start))
                if let setter = JSWriteCache.findSetter(cache, of: receiver.knownObject),
                    let setterCode = setter._withUnsafeGuaranteedRef({
                        $0.codeToEnter?.takeUnretainedValue()
                    })
                {
                    code.ensureTier2Feedback().recordTransientCallee(at: word, code: setterCode)
                }
            }

        default:
            break
        }
    }
}
