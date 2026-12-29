/// Standalone typed SSA intermediate representation, bytecode-to-SSA front-end,
/// and structural verifier for the Tier-2 optimizing JIT.

// MARK: - Feedback Protocol

/// Property read-cache entry kind mirrored from `JSReadEntry.Kind` for Tier-2 speculation.
enum IRReadEntryKind: UInt8, Equatable, Hashable, Sendable {
    case data
    case getter
    case absent
}

/// Monomorphic property read (or setter) cache snapshot describing the receiver shape,
/// up to 5 prototype hop shapes, holder slot, and entry kind.
struct IRReadCacheEntry: Equatable, Hashable, Sendable {
    let receiverShapeID: UInt32
    let slot: Int
    let depth: UInt8
    let hop0: UInt32
    let hop1: UInt32
    let hop2: UInt32
    let hop3: UInt32
    let hop4: UInt32
    let kind: IRReadEntryKind

    func hop(at index: Int) -> UInt32 {
        switch index {
        case 0: hop0
        case 1: hop1
        case 2: hop2
        case 3: hop3
        default: hop4
        }
    }
}

/// Read-only view of runtime profiling feedback consumed by the Tier-2 IR builder and optimizer.
///
/// Kept deliberately small and decoupled from interpreter storage so any runtime feedback collector
/// can conform without circular dependencies.
protocol Tier2IRFeedback {
    /// Returns the monomorphic JS callee bytecode observed at `word` (call site or getter read),
    /// or `nil` if unprofiled, polymorphic, or native.
    func monomorphicCallee(at word: Int) -> JSBytecode?

    /// Returns the bitmask of value types observed at bytecode offset `word`.
    func observedTypes(at word: Int) -> IRTypeMask

    /// Returns monomorphic property read cache feedback for read-cache slot `index`, or `nil`.
    func monomorphicReadCache(at index: Int) -> (shapeID: UInt32, slot: Int, isOwn: Bool)?

    /// Returns a full monomorphic read-cache entry (own data, prototype data, own/prototype getter,
    /// or absent property) for read-cache slot `index`, or `nil`.
    func monomorphicReadEntry(at index: Int) -> IRReadCacheEntry?

    /// Returns polymorphic property read-cache entries (up to 4) for read-cache slot `index`.
    func polymorphicReadEntries(at index: Int) -> [IRReadCacheEntry]

    /// Returns polymorphic `(receiverShapeID, protoShapeID, callee)` observations at `callNamed` site `word`.
    func polymorphicCallees(at word: Int) -> [(shapeID: UInt32, protoShapeID: UInt32, callee: JSBytecode)]

    /// Returns a monomorphic setter entry (own or prototype) for write-cache slot `index`, or `nil`.
    func monomorphicSetterEntry(at index: Int) -> IRReadCacheEntry?

    /// Returns monomorphic property write cache feedback for write-cache slot `index`, or `nil`.
    func monomorphicWriteCache(at index: Int) -> (
        beforeShapeID: UInt32, afterShapeID: UInt32, slot: Int
    )?

    /// Optional feedback for a nested callee (enables multi-level speculative inlining).
    func calleeFeedback(for code: JSBytecode) -> (any Tier2IRFeedback)?

    /// Optional typed-array element kind observed at an element access or length site `word`.
    func observedTypedArrayKind(at word: Int) -> JSTypedElementKind?

    /// Optional hint that a `callMethod` site at `word` invokes `Function.prototype.call`.
    func isForwardingCall(at word: Int) -> Bool

    /// Optional monomorphic `Math.*` intrinsic observed at `callNamed` site `word`.
    func monomorphicMathIntrinsic(at word: Int) -> (intrinsic: IRMathIntrinsic, directPtr: UInt64)?

    /// Optional monomorphic 1-arg `Array.prototype.push` or 0-arg `Array.prototype.pop` observed at `word`.
    func monomorphicArrayIntrinsic(
        at word: Int,
        cacheIndex: Int,
        propName: String
    ) -> (isPush: Bool, directPtr: UInt64)?
}

extension Tier2IRFeedback {
    func monomorphicReadEntry(at index: Int) -> IRReadCacheEntry? {
        guard let rc = monomorphicReadCache(at: index), rc.isOwn else { return nil }
        return IRReadCacheEntry(
            receiverShapeID: rc.shapeID,
            slot: rc.slot,
            depth: 0,
            hop0: 0,
            hop1: 0,
            hop2: 0,
            hop3: 0,
            hop4: 0,
            kind: .data
        )
    }
    func polymorphicReadEntries(at index: Int) -> [IRReadCacheEntry] {
        if let mono = monomorphicReadEntry(at: index) { return [mono] }
        return []
    }
    func polymorphicCallees(at word: Int) -> [(shapeID: UInt32, protoShapeID: UInt32, callee: JSBytecode)] {
        []
    }
    func monomorphicSetterEntry(at index: Int) -> IRReadCacheEntry? { nil }
    func calleeFeedback(for code: JSBytecode) -> (any Tier2IRFeedback)? { nil }
    func observedTypedArrayKind(at word: Int) -> JSTypedElementKind? { nil }
    func isForwardingCall(at word: Int) -> Bool { false }
    func monomorphicMathIntrinsic(at word: Int) -> (intrinsic: IRMathIntrinsic, directPtr: UInt64)? { nil }
    func monomorphicArrayIntrinsic(
        at word: Int,
        cacheIndex: Int,
        propName: String
    ) -> (isPush: Bool, directPtr: UInt64)? {
        nil
    }
}

// MARK: - IR Types & Value Masks

/// Static SSA value representation type.
enum IRType: UInt8, Equatable, Hashable, Sendable, CustomStringConvertible {
    /// Unboxed signed 32-bit integer (in GPR).
    case int32
    /// Unboxed IEEE-754 double (in FP register).
    case float64
    /// Unboxed Boolean (`0` or `1` in GPR).
    case bool
    /// Tagged JSValue proven to be a `JSObject`.
    case object
    /// Tagged JSValue proven to be a `JSString`.
    case string
    /// General tagged `JSValue`.
    case tagged
    /// Internal non-JS raw storage pointer (e.g., dense/typed array backing buffer).
    /// Must never escape into a JS value position or deopt snapshot.
    case rawPtr

    /// Whether this type uses the tagged `JSValue` representation.
    var isTaggedCompatible: Bool {
        switch self {
        case .tagged, .object, .string: return true
        case .int32, .float64, .bool, .rawPtr: return false
        }
    }

    var description: String {
        switch self {
        case .int32: return "i32"
        case .float64: return "f64"
        case .bool: return "bool"
        case .object: return "obj"
        case .string: return "str"
        case .tagged: return "val"
        case .rawPtr: return "ptr"
        }
    }
}

/// Bitmask of runtime JS value types observed by profiling feedback.
struct IRTypeMask: OptionSet, Hashable, Sendable, CustomStringConvertible {
    let rawValue: UInt16

    init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    static let int32 = IRTypeMask(rawValue: 1 << 0)
    static let float64 = IRTypeMask(rawValue: 1 << 1)
    static let bool = IRTypeMask(rawValue: 1 << 2)
    static let object = IRTypeMask(rawValue: 1 << 3)
    static let string = IRTypeMask(rawValue: 1 << 4)
    static let nullish = IRTypeMask(rawValue: 1 << 5)
    static let other = IRTypeMask(rawValue: 1 << 6)
    static let denseArray = IRTypeMask(rawValue: 1 << 7)
    static let typedArray = IRTypeMask(rawValue: 1 << 8)
    static let function = IRTypeMask(rawValue: 1 << 9)

    static let number: IRTypeMask = [.int32, .float64]
    static let anyObject: IRTypeMask = [.object, .denseArray, .typedArray, .function]
    static let any: IRTypeMask = [
        .int32, .float64, .bool, .object, .string, .nullish, .other,
        .denseArray, .typedArray, .function,
    ]

    var isOnlyInt32: Bool { self == .int32 }
    var isOnlyNumber: Bool { !isEmpty && isSubset(of: .number) }
    var isOnlyBool: Bool { self == .bool }
    var isOnlyString: Bool { self == .string }
    var isOnlyObject: Bool { !isEmpty && isSubset(of: .anyObject) }
    var isOnlyDenseArray: Bool { self == .denseArray }
    var isOnlyTypedArray: Bool { self == .typedArray }
    var isOnlyFunction: Bool { self == .function }

    var description: String {
        if isEmpty { return "none" }
        var parts: [String] = []
        if contains(.int32) { parts.append("i32") }
        if contains(.float64) { parts.append("f64") }
        if contains(.bool) { parts.append("bool") }
        if contains(.object) { parts.append("obj") }
        if contains(.denseArray) { parts.append("denseArr") }
        if contains(.typedArray) { parts.append("typedArr") }
        if contains(.function) { parts.append("fn") }
        if contains(.string) { parts.append("str") }
        if contains(.nullish) { parts.append("nullish") }
        if contains(.other) { parts.append("other") }
        return parts.joined(separator: "|")
    }
}

// MARK: - SSA Values, Operators & Instructions

/// A typed SSA value reference.
struct IRValue: Equatable, Hashable, Sendable, CustomStringConvertible {
    let id: Int
    var type: IRType

    var description: String { "v\(id):\(type)" }
}

/// Comparison predicates for unboxed and generic comparisons.
enum IRCompareOp: UInt8, Equatable, Hashable, Sendable, CustomStringConvertible {
    case lt
    case le
    case gt
    case ge
    case eq
    case ne

    var description: String {
        switch self {
        case .lt: return "<"
        case .le: return "<="
        case .gt: return ">"
        case .ge: return ">="
        case .eq: return "==="
        case .ne: return "!=="
        }
    }
}

/// Bitwise binary operations.
enum IRBitwiseOp: UInt8, Equatable, Hashable, Sendable, CustomStringConvertible {
    case and
    case or
    case xor
    case shl
    case shr
    case ushr

    var description: String {
        switch self {
        case .and: return "&"
        case .or: return "|"
        case .xor: return "^"
        case .shl: return "<<"
        case .shr: return ">>"
        case .ushr: return ">>>"
        }
    }
}

/// Incoming edge for a `phi` instruction.
struct IRPhiIncoming: Equatable, Hashable, Sendable {
    var fromBlock: Int
    var value: IRValue
}

/// Operations in the Tier-2 SSA IR.
enum IROp {
    // MARK: Constants & Parameters
    case constInt32(Int32)
    case constFloat64(Double)
    case constBool(Bool)
    case constString(String)
    case constNull
    case constUndefined
    /// Opaque constant loaded from `code.constants[index]` (for BigInt/other primitives).
    case constTagged(code: JSBytecode, constantIndex: Int)
    /// Function parameter: `-2` = function, `-1` = `this`, `0..<parameterCount` = arguments.
    case param(index: Int)
    case phi([IRPhiIncoming])

    // MARK: Explicit Speculative Guards (void result)
    case guardInt32(IRValue, deoptID: Int)
    case guardNumber(IRValue, deoptID: Int)
    case guardBool(IRValue, deoptID: Int)
    case guardObject(IRValue, deoptID: Int)
    case guardString(IRValue, deoptID: Int)
    case guardShape(IRValue, shapeID: UInt32, deoptID: Int)
    case guardProtoChain(IRValue, entry: IRReadCacheEntry, deoptID: Int)
    case guardFunction(IRValue, expectedCode: JSBytecode, deoptID: Int)
    case guardNativeDirect(IRValue, expectedDirect: UInt64, deoptID: Int)
    case guardDenseArray(IRValue, deoptID: Int)
    case guardTypedArray(IRValue, kind: JSTypedElementKind, deoptID: Int)
    case guardBounds(index: IRValue, length: IRValue, deoptID: Int)
    /// Guards that `Array.prototype[Symbol.iterator]` has not been modified (protects scalar-replaced destructuring).
    case guardArrayIteratorIntact(deoptID: Int)
    /// Guards that `array` is a pristine dense array with standard `Array.prototype[Symbol.iterator]`
    /// and returnless array iterators (protects lowered dense-array `for-of` / destructuring).
    case guardPristineArrayIter(IRValue, deoptID: Int)

    // MARK: Unboxed Int32 Arithmetic, Bitwise & Compare
    case addI32(IRValue, IRValue, deoptID: Int)
    case subI32(IRValue, IRValue, deoptID: Int)
    case mulI32(IRValue, IRValue, deoptID: Int)
    /// Wrapping 32-bit integer arithmetic (no overflow deopt; emitted when all uses truncate to int32).
    case addI32Wrap(IRValue, IRValue)
    case subI32Wrap(IRValue, IRValue)
    case mulI32Wrap(IRValue, IRValue)
    case remI32(IRValue, IRValue, deoptID: Int)
    case negI32(IRValue, deoptID: Int)
    case bitAndI32(IRValue, IRValue)
    case bitOrI32(IRValue, IRValue)
    case bitXorI32(IRValue, IRValue)
    case bitNotI32(IRValue)
    case shlI32(IRValue, IRValue)
    case shrI32(IRValue, IRValue)
    case ushrI32(IRValue, IRValue, deoptID: Int)
    /// Unsigned right shift keeping the raw 32-bit bit pattern (no sign-bit deopt; used when all uses are bitwise).
    case ushrI32Raw(IRValue, IRValue)
    case cmpI32(IRCompareOp, IRValue, IRValue)

    // MARK: Unboxed Float64 Arithmetic & Compare
    case addF64(IRValue, IRValue)
    case subF64(IRValue, IRValue)
    case mulF64(IRValue, IRValue)
    case divF64(IRValue, IRValue)
    case remF64(IRValue, IRValue)
    case powF64(IRValue, IRValue)
    case negF64(IRValue)
    case cmpF64(IRCompareOp, IRValue, IRValue)
    case mathUnaryF64(IRMathIntrinsic, IRValue)
    case mathBinaryF64(IRMathIntrinsic, IRValue, IRValue)
    case mathClz32(IRValue)
    case mathImul(IRValue, IRValue)

    // MARK: Generic Tagged Arithmetic, Compare & Conversions
    case genericAdd(IRValue, IRValue, deoptID: Int)
    case genericSub(IRValue, IRValue, deoptID: Int)
    case genericMul(IRValue, IRValue, deoptID: Int)
    case genericDiv(IRValue, IRValue, deoptID: Int)
    case genericRem(IRValue, IRValue, deoptID: Int)
    case genericPow(IRValue, IRValue, deoptID: Int)
    case genericNeg(IRValue, deoptID: Int)
    case genericBitOp(IRBitwiseOp, IRValue, IRValue, deoptID: Int)
    case genericBitNot(IRValue, deoptID: Int)
    case genericCmp(IRCompareOp, IRValue, IRValue, deoptID: Int)
    case strictEq(IRValue, IRValue)
    case strictNe(IRValue, IRValue)
    case isNullish(IRValue)
    case isUndefined(IRValue)
    case toNumber(IRValue, deoptID: Int)
    case toBool(IRValue)
    case logicalNot(IRValue)

    // MARK: Box / Unbox & Numeric Conversions
    case boxInt32(IRValue)
    case boxFloat64(IRValue)
    case boxBool(IRValue)
    /// Packs an unsigned 32-bit array-iterator index into the raw payload bits of a `.number` `JSValue`.
    case boxRawBitsI32(IRValue)
    case unboxInt32(IRValue, deoptID: Int)
    case unboxFloat64(IRValue, deoptID: Int)
    case unboxBool(IRValue, deoptID: Int)
    /// Extracts a non-negative 32-bit array-iterator index from the raw payload bits of a `.number` `JSValue`.
    case unboxRawBitsI32(IRValue, deoptID: Int)
    case i32ToF64(IRValue)
    case f64ToI32(IRValue, deoptID: Int)
    case f64ToI32Trunc(IRValue)

    // MARK: Speculative Property, Array & String Ops
    case loadOwnSlot(object: IRValue, slot: Int)
    case loadProtoSlot(object: IRValue, depth: UInt8, slot: Int)
    case loadPolySlot(object: IRValue, entries: [IRReadCacheEntry], deoptID: Int)
    case checkShape(object: IRValue, shapeID: UInt32, protoShapeID: UInt32?)
    case loadSuperBase(function: IRValue, deoptID: Int)
    case storeOwnSlot(object: IRValue, slot: Int, value: IRValue, newShapeID: UInt32?)
    case loadDenseElem(storage: IRValue, index: IRValue, deoptID: Int)
    case storeDenseElem(storage: IRValue, index: IRValue, value: IRValue)
    case arrayPush1(array: IRValue, value: IRValue, deoptID: Int)
    case arrayPop(array: IRValue, deoptID: Int)
    case loadTypedElem(storage: IRValue, index: IRValue, kind: JSTypedElementKind)
    case storeTypedElem(storage: IRValue, index: IRValue, value: IRValue, kind: JSTypedElementKind)
    case loadArrayLength(array: IRValue)
    case loadArrayStorage(array: IRValue)
    case loadStringNarrowBytes(string: IRValue)
    case loadCharCodeFast(string: IRValue, narrowBytes: IRValue, index: IRValue)
    case charFromCode(codeUnit: IRValue)
    case loadCharCode(string: IRValue, index: IRValue)
    case stringLength(string: IRValue)
    /// Speculative cached variable load (fixed lexical slot or cached global own-data slot); deopts on miss.
    /// When `scopeOwner` is non-nil (an inlined closure callee), resolves the lexical binding from
    /// `scopeOwner->closureRef` instead of `rFrame->scope`.
    case loadEnvVar(
        code: JSBytecode,
        varOffset: Int,
        isGlobal: Bool,
        globalSlot: Int32,
        scopeOwner: IRValue?,
        deoptID: Int
    )
    /// Speculative cached variable store (fixed lexical slot or cached global own-data slot); deopts on miss.
    case storeEnvVar(
        code: JSBytecode,
        varOffset: Int,
        isGlobal: Bool,
        globalSlot: Int32,
        value: IRValue,
        scopeOwner: IRValue?,
        deoptID: Int
    )

    // MARK: Array Literal & Iterator Ops
    /// Allocates a small dense array `[elems...]`, tagged with pre-allocation `deoptID`
    /// so non-escaping destructuring (`[a, b] = [b, a]`, `[a, b, c] = ...`, `[x, , ...r] = ...`)
    /// can be scalar-replaced cleanly.
    case allocArray(elems: [IRValue], deoptID: Int)
    case iterInit(source: IRValue, deoptID: Int)
    case iterNextValue(iterator: IRValue, indexHint: Int, deoptID: Int)
    case iterRest(iterator: IRValue, startIndex: Int, deoptID: Int)
    case iterClose(iterator: IRValue, deoptID: Int)
    /// Fast inline close for a lowered dense-array iterator: no-op when `iterator` is `undefined`
    /// or `(pristine dense array, raw-bit number index)`, otherwise deopts to interpreter.
    case iterCloseFast(iterator: IRValue, nextOrPos: IRValue, deoptID: Int)

    // MARK: Calls, Runtime Fallbacks & Loop Markers
    case callDirect(
        callee: JSBytecode,
        calleeValue: IRValue?,
        receiver: IRValue,
        args: [IRValue],
        resultReg: Int,
        resumeWord: Int,
        deoptID: Int
    )
    case callGeneric(
        callee: IRValue,
        receiver: IRValue,
        args: [IRValue],
        isMethod: Bool,
        nameIndex: Int?,
        readCacheIndex: Int?,
        resultReg: Int,
        resumeWord: Int,
        deoptID: Int
    )
    case runtimeFallback(bytecodeWord: Int, operands: [IRValue], deoptID: Int)
    case osrEntry(bytecodeWord: Int, liveRegs: [Int])
    case stepCheck(cost: Int, deoptID: Int)

    // MARK: Terminators
    case jump(target: Int)
    case branch(condition: IRValue, trueTarget: Int, falseTarget: Int)
    case switchI32(value: IRValue, low: Int32, targets: [Int], defaultTarget: Int)
    case returnVal(IRValue)
    case throwVal(IRValue, deoptID: Int)
    case unreachable
}

/// Memory/aliasing effect category used by GVN, LICM, and DCE.
enum IRMemoryEffect: Equatable, Sendable {
    case none
    case readHeap
    case guardCheck
    case writeSlot(slot: Int, changesShape: Bool)
    case writeElement
    case resizeArray
    case writeEnvVar(varOffset: Int, isGlobal: Bool, globalSlot: Int32)
    case clobberAll
}

extension IROp {
    var isPhi: Bool {
        if case .phi = self { return true }
        return false
    }

    var isTerminator: Bool {
        switch self {
        case .jump, .branch, .switchI32, .returnVal, .throwVal, .unreachable:
            return true
        default:
            return false
        }
    }

    var isGuard: Bool {
        switch self {
        case .guardInt32, .guardNumber, .guardBool, .guardObject, .guardString,
            .guardShape, .guardProtoChain, .guardFunction, .guardNativeDirect, .guardDenseArray,
            .guardTypedArray, .guardBounds, .guardArrayIteratorIntact, .guardPristineArrayIter:
            return true
        default:
            return false
        }
    }

    /// Whether this instruction has observable side effects or control-flow obligations that prevent DCE
    /// when its result is unused.
    var hasSideEffects: Bool {
        switch self {
        case .constInt32, .constFloat64, .constBool, .constString, .constNull, .constUndefined,
            .constTagged, .param, .phi,
            .addI32Wrap, .subI32Wrap, .mulI32Wrap, .ushrI32Raw,
            .bitAndI32, .bitOrI32, .bitXorI32, .bitNotI32, .shlI32, .shrI32, .cmpI32,
            .addF64, .subF64, .mulF64, .divF64, .remF64, .powF64, .negF64, .cmpF64,
            .mathUnaryF64, .mathBinaryF64, .mathClz32, .mathImul,
            .strictEq, .strictNe, .isNullish, .isUndefined, .toBool, .logicalNot,
            .boxInt32, .boxFloat64, .boxBool, .boxRawBitsI32, .i32ToF64, .f64ToI32Trunc,
            .loadOwnSlot, .loadProtoSlot, .checkShape, .loadTypedElem, .loadArrayLength, .loadArrayStorage,
            .loadStringNarrowBytes, .loadCharCodeFast, .charFromCode, .loadCharCode, .stringLength,
            .loadEnvVar, .allocArray:
            return false
        case .addI32, .subI32, .mulI32, .remI32, .negI32, .ushrI32,
            .unboxInt32, .unboxFloat64, .unboxBool, .unboxRawBitsI32, .f64ToI32,
            .loadDenseElem:
            // These ops only read pure/guarded data and can only deopt (never visibly mutate JS state);
            // if unused, omitting them is semantics-preserving.
            return false
        case .guardInt32, .guardNumber, .guardBool, .guardObject, .guardString,
            .guardShape, .guardProtoChain, .guardFunction, .guardNativeDirect, .guardDenseArray,
            .guardTypedArray, .guardBounds, .guardArrayIteratorIntact, .guardPristineArrayIter,
            .genericAdd, .genericSub, .genericMul, .genericDiv, .genericRem, .genericPow,
            .genericNeg, .genericBitOp, .genericBitNot, .genericCmp, .toNumber,
            .loadPolySlot, .loadSuperBase,
            .storeOwnSlot, .storeDenseElem, .storeTypedElem, .storeEnvVar,
            .arrayPush1, .arrayPop,
            .iterInit, .iterNextValue, .iterRest, .iterClose, .iterCloseFast,
            .callDirect, .callGeneric, .runtimeFallback, .osrEntry, .stepCheck,
            .jump, .branch, .switchI32, .returnVal, .throwVal, .unreachable:
            return true
        }
    }

    var memoryEffect: IRMemoryEffect {
        switch self {
        case .constInt32, .constFloat64, .constBool, .constString, .constNull, .constUndefined,
            .constTagged, .param, .phi,
            .addI32, .subI32, .mulI32, .addI32Wrap, .subI32Wrap, .mulI32Wrap, .remI32, .negI32,
            .bitAndI32, .bitOrI32, .bitXorI32, .bitNotI32, .shlI32, .shrI32, .ushrI32, .ushrI32Raw, .cmpI32,
            .addF64, .subF64, .mulF64, .divF64, .remF64, .powF64, .negF64, .cmpF64,
            .mathUnaryF64, .mathBinaryF64, .mathClz32, .mathImul,
            .strictEq, .strictNe, .isNullish, .isUndefined, .toBool, .logicalNot,
            .boxInt32, .boxFloat64, .boxBool, .boxRawBitsI32,
            .unboxInt32, .unboxFloat64, .unboxBool, .unboxRawBitsI32,
            .i32ToF64, .f64ToI32, .f64ToI32Trunc,
            .loadStringNarrowBytes, .loadCharCodeFast, .charFromCode, .loadCharCode, .stringLength,
            .allocArray, .osrEntry, .stepCheck,
            .jump, .branch, .switchI32, .returnVal, .unreachable:
            return .none
        case .guardInt32, .guardNumber, .guardBool, .guardObject, .guardString,
            .guardShape, .guardProtoChain, .guardFunction, .guardNativeDirect, .guardDenseArray,
            .guardTypedArray, .guardBounds, .guardArrayIteratorIntact, .guardPristineArrayIter,
            .iterCloseFast:
            return .guardCheck
        case .loadOwnSlot, .loadProtoSlot, .loadPolySlot, .checkShape, .loadSuperBase,
            .loadDenseElem, .loadTypedElem, .loadArrayLength,
            .loadArrayStorage, .loadEnvVar:
            return .readHeap
        case .storeOwnSlot(_, let slot, _, let newShapeID):
            return .writeSlot(slot: slot, changesShape: newShapeID != nil)
        case .storeDenseElem, .storeTypedElem:
            return .writeElement
        case .arrayPush1, .arrayPop:
            return .resizeArray
        case .storeEnvVar(_, let varOffset, let isGlobal, let globalSlot, _, _, _):
            return .writeEnvVar(varOffset: varOffset, isGlobal: isGlobal, globalSlot: globalSlot)
        case .genericAdd, .genericSub, .genericMul, .genericDiv, .genericRem, .genericPow,
            .genericNeg, .genericBitOp, .genericBitNot, .genericCmp, .toNumber,
            .iterInit, .iterNextValue, .iterRest, .iterClose,
            .callDirect, .callGeneric, .runtimeFallback, .throwVal:
            return .clobberAll
        }
    }

    /// The `deoptID` referenced by this operation, if any.
    var deoptID: Int? {
        switch self {
        case .guardInt32(_, let id), .guardNumber(_, let id), .guardBool(_, let id),
            .guardObject(_, let id), .guardString(_, let id),
            .guardShape(_, _, let id), .guardProtoChain(_, _, let id), .guardFunction(_, _, let id),
            .guardNativeDirect(_, _, let id),
            .guardDenseArray(_, let id), .guardTypedArray(_, _, let id),
            .guardBounds(_, _, let id), .guardArrayIteratorIntact(let id),
            .guardPristineArrayIter(_, let id),
            .addI32(_, _, let id), .subI32(_, _, let id), .mulI32(_, _, let id),
            .remI32(_, _, let id), .negI32(_, let id), .ushrI32(_, _, let id),
            .genericAdd(_, _, let id), .genericSub(_, _, let id), .genericMul(_, _, let id),
            .genericDiv(_, _, let id), .genericRem(_, _, let id), .genericPow(_, _, let id),
            .genericNeg(_, let id), .genericBitOp(_, _, _, let id), .genericBitNot(_, let id),
            .genericCmp(_, _, _, let id), .toNumber(_, let id),
            .unboxInt32(_, let id), .unboxFloat64(_, let id), .unboxBool(_, let id),
            .unboxRawBitsI32(_, let id),
            .f64ToI32(_, let id), .loadPolySlot(_, _, let id), .loadSuperBase(_, let id),
            .loadDenseElem(_, _, let id),
            .arrayPush1(_, _, let id), .arrayPop(_, let id),
            .loadEnvVar(_, _, _, _, _, let id), .storeEnvVar(_, _, _, _, _, _, let id),
            .allocArray(_, let id), .iterInit(_, let id),
            .iterNextValue(_, _, let id), .iterRest(_, _, let id), .iterClose(_, let id),
            .iterCloseFast(_, _, let id),
            .callDirect(_, _, _, _, _, _, let id),
            .callGeneric(_, _, _, _, _, _, _, _, let id),
            .runtimeFallback(_, _, let id), .stepCheck(_, let id), .throwVal(_, let id):
            return id
        default:
            return nil
        }
    }

    /// Rewrites this op's `deoptID` (if it carries one) to `newID`.
    mutating func setDeoptID(_ newID: Int) {
        switch self {
        case .guardInt32(let v, _): self = .guardInt32(v, deoptID: newID)
        case .guardNumber(let v, _): self = .guardNumber(v, deoptID: newID)
        case .guardBool(let v, _): self = .guardBool(v, deoptID: newID)
        case .guardObject(let v, _): self = .guardObject(v, deoptID: newID)
        case .guardString(let v, _): self = .guardString(v, deoptID: newID)
        case .guardShape(let v, let s, _): self = .guardShape(v, shapeID: s, deoptID: newID)
        case .guardProtoChain(let v, let e, _): self = .guardProtoChain(v, entry: e, deoptID: newID)
        case .guardFunction(let v, let c, _): self = .guardFunction(v, expectedCode: c, deoptID: newID)
        case .guardNativeDirect(let v, let p, _):
            self = .guardNativeDirect(v, expectedDirect: p, deoptID: newID)
        case .guardDenseArray(let v, _): self = .guardDenseArray(v, deoptID: newID)
        case .guardTypedArray(let v, let k, _): self = .guardTypedArray(v, kind: k, deoptID: newID)
        case .guardBounds(let i, let l, _): self = .guardBounds(index: i, length: l, deoptID: newID)
        case .guardArrayIteratorIntact: self = .guardArrayIteratorIntact(deoptID: newID)
        case .guardPristineArrayIter(let a, _): self = .guardPristineArrayIter(a, deoptID: newID)
        case .addI32(let a, let b, _): self = .addI32(a, b, deoptID: newID)
        case .subI32(let a, let b, _): self = .subI32(a, b, deoptID: newID)
        case .mulI32(let a, let b, _): self = .mulI32(a, b, deoptID: newID)
        case .remI32(let a, let b, _): self = .remI32(a, b, deoptID: newID)
        case .negI32(let a, _): self = .negI32(a, deoptID: newID)
        case .ushrI32(let a, let b, _): self = .ushrI32(a, b, deoptID: newID)
        case .genericAdd(let a, let b, _): self = .genericAdd(a, b, deoptID: newID)
        case .genericSub(let a, let b, _): self = .genericSub(a, b, deoptID: newID)
        case .genericMul(let a, let b, _): self = .genericMul(a, b, deoptID: newID)
        case .genericDiv(let a, let b, _): self = .genericDiv(a, b, deoptID: newID)
        case .genericRem(let a, let b, _): self = .genericRem(a, b, deoptID: newID)
        case .genericPow(let a, let b, _): self = .genericPow(a, b, deoptID: newID)
        case .genericNeg(let a, _): self = .genericNeg(a, deoptID: newID)
        case .genericBitOp(let op, let a, let b, _): self = .genericBitOp(op, a, b, deoptID: newID)
        case .genericBitNot(let a, _): self = .genericBitNot(a, deoptID: newID)
        case .genericCmp(let op, let a, let b, _): self = .genericCmp(op, a, b, deoptID: newID)
        case .toNumber(let a, _): self = .toNumber(a, deoptID: newID)
        case .unboxInt32(let a, _): self = .unboxInt32(a, deoptID: newID)
        case .unboxFloat64(let a, _): self = .unboxFloat64(a, deoptID: newID)
        case .unboxBool(let a, _): self = .unboxBool(a, deoptID: newID)
        case .unboxRawBitsI32(let a, _): self = .unboxRawBitsI32(a, deoptID: newID)
        case .f64ToI32(let a, _): self = .f64ToI32(a, deoptID: newID)
        case .loadPolySlot(let o, let e, _):
            self = .loadPolySlot(object: o, entries: e, deoptID: newID)
        case .loadSuperBase(let f, _):
            self = .loadSuperBase(function: f, deoptID: newID)
        case .loadDenseElem(let s, let i, _): self = .loadDenseElem(storage: s, index: i, deoptID: newID)
        case .arrayPush1(let a, let v, _): self = .arrayPush1(array: a, value: v, deoptID: newID)
        case .arrayPop(let a, _): self = .arrayPop(array: a, deoptID: newID)
        case .loadEnvVar(let c, let off, let g, let gs, let owner, _):
            self = .loadEnvVar(
                code: c,
                varOffset: off,
                isGlobal: g,
                globalSlot: gs,
                scopeOwner: owner,
                deoptID: newID
            )
        case .storeEnvVar(let c, let off, let g, let gs, let val, let owner, _):
            self = .storeEnvVar(
                code: c,
                varOffset: off,
                isGlobal: g,
                globalSlot: gs,
                value: val,
                scopeOwner: owner,
                deoptID: newID
            )
        case .allocArray(let elems, _): self = .allocArray(elems: elems, deoptID: newID)
        case .iterInit(let s, _): self = .iterInit(source: s, deoptID: newID)
        case .iterNextValue(let it, let idx, _):
            self = .iterNextValue(iterator: it, indexHint: idx, deoptID: newID)
        case .iterRest(let it, let idx, _):
            self = .iterRest(iterator: it, startIndex: idx, deoptID: newID)
        case .iterClose(let it, _): self = .iterClose(iterator: it, deoptID: newID)
        case .iterCloseFast(let it, let nxt, _):
            self = .iterCloseFast(iterator: it, nextOrPos: nxt, deoptID: newID)
        case .callDirect(let c, let cv, let r, let a, let reg, let w, _):
            self = .callDirect(
                callee: c,
                calleeValue: cv,
                receiver: r,
                args: a,
                resultReg: reg,
                resumeWord: w,
                deoptID: newID
            )
        case .callGeneric(let c, let r, let a, let m, let n, let rc, let reg, let w, _):
            self = .callGeneric(
                callee: c,
                receiver: r,
                args: a,
                isMethod: m,
                nameIndex: n,
                readCacheIndex: rc,
                resultReg: reg,
                resumeWord: w,
                deoptID: newID
            )
        case .runtimeFallback(let w, let ops, _):
            self = .runtimeFallback(bytecodeWord: w, operands: ops, deoptID: newID)
        case .stepCheck(let c, _): self = .stepCheck(cost: c, deoptID: newID)
        case .throwVal(let v, _): self = .throwVal(v, deoptID: newID)
        default: break
        }
    }

    /// Successor block IDs if this op is a terminator.
    var successorTargets: [Int] {
        switch self {
        case .jump(let target): return [target]
        case .branch(_, let t, let f): return t == f ? [t] : [t, f]
        case .switchI32(_, _, let targets, let def):
            var result: [Int] = []
            for t in targets where !result.contains(t) { result.append(t) }
            if !result.contains(def) { result.append(def) }
            return result
        case .returnVal, .throwVal, .unreachable:
            return []
        default:
            return []
        }
    }

    /// All SSA `IRValue` operands read by this operation.
    var operands: [IRValue] {
        switch self {
        case .constInt32, .constFloat64, .constBool, .constString, .constNull, .constUndefined,
            .constTagged, .param, .guardArrayIteratorIntact, .osrEntry, .stepCheck,
            .jump, .unreachable:
            return []
        case .loadEnvVar(_, _, _, _, let owner, _):
            return owner.map { [$0] } ?? []
        case .storeEnvVar(_, _, _, _, let val, let owner, _):
            return owner.map { [val, $0] } ?? [val]
        case .phi(let incoming):
            return incoming.map(\.value)
        case .guardInt32(let a, _), .guardNumber(let a, _), .guardBool(let a, _),
            .guardObject(let a, _), .guardString(let a, _),
            .guardShape(let a, _, _), .guardProtoChain(let a, _, _), .guardFunction(let a, _, _),
            .guardNativeDirect(let a, _, _),
            .guardDenseArray(let a, _), .guardTypedArray(let a, _, _),
            .guardPristineArrayIter(let a, _),
            .negI32(let a, _), .bitNotI32(let a), .negF64(let a),
            .mathUnaryF64(_, let a), .mathClz32(let a),
            .genericNeg(let a, _), .genericBitNot(let a, _),
            .isNullish(let a), .isUndefined(let a), .toNumber(let a, _),
            .toBool(let a), .logicalNot(let a),
            .boxInt32(let a), .boxFloat64(let a), .boxBool(let a), .boxRawBitsI32(let a),
            .unboxInt32(let a, _), .unboxFloat64(let a, _), .unboxBool(let a, _),
            .unboxRawBitsI32(let a, _),
            .i32ToF64(let a), .f64ToI32(let a, _), .f64ToI32Trunc(let a),
            .loadOwnSlot(let a, _), .loadProtoSlot(let a, _, _),
            .loadPolySlot(let a, _, _), .checkShape(let a, _, _), .loadSuperBase(let a, _),
            .loadArrayLength(let a), .loadArrayStorage(let a), .arrayPop(let a, _),
            .loadStringNarrowBytes(let a), .charFromCode(let a),
            .stringLength(let a), .iterInit(let a, _), .iterNextValue(let a, _, _),
            .iterRest(let a, _, _), .iterClose(let a, _), .branch(let a, _, _),
            .switchI32(let a, _, _, _),
            .returnVal(let a), .throwVal(let a, _):
            return [a]
        case .guardBounds(let a, let b, _),
            .addI32(let a, let b, _), .subI32(let a, let b, _), .mulI32(let a, let b, _),
            .addI32Wrap(let a, let b), .subI32Wrap(let a, let b), .mulI32Wrap(let a, let b),
            .remI32(let a, let b, _),
            .bitAndI32(let a, let b), .bitOrI32(let a, let b), .bitXorI32(let a, let b),
            .shlI32(let a, let b), .shrI32(let a, let b), .ushrI32(let a, let b, _),
            .ushrI32Raw(let a, let b),
            .cmpI32(_, let a, let b),
            .addF64(let a, let b), .subF64(let a, let b), .mulF64(let a, let b),
            .divF64(let a, let b), .remF64(let a, let b), .powF64(let a, let b),
            .mathBinaryF64(_, let a, let b), .mathImul(let a, let b),
            .cmpF64(_, let a, let b),
            .genericAdd(let a, let b, _), .genericSub(let a, let b, _),
            .genericMul(let a, let b, _), .genericDiv(let a, let b, _),
            .genericRem(let a, let b, _), .genericPow(let a, let b, _),
            .genericBitOp(_, let a, let b, _), .genericCmp(_, let a, let b, _),
            .strictEq(let a, let b), .strictNe(let a, let b),
            .loadDenseElem(let a, let b, _), .loadTypedElem(let a, let b, _),
            .arrayPush1(let a, let b, _),
            .loadCharCode(let a, let b), .iterCloseFast(let a, let b, _):
            return [a, b]
        case .allocArray(let elems, _):
            return elems
        case .storeOwnSlot(let a, _, let b, _):
            return [a, b]
        case .storeDenseElem(let a, let b, let c), .storeTypedElem(let a, let b, let c, _),
            .loadCharCodeFast(let a, let b, let c):
            return [a, b, c]
        case .callDirect(_, let calleeVal, let receiver, let args, _, _, _):
            var result: [IRValue] = []
            if let calleeVal { result.append(calleeVal) }
            result.append(receiver)
            result.append(contentsOf: args)
            return result
        case .callGeneric(let callee, let receiver, let args, _, _, _, _, _, _):
            var result = [callee, receiver]
            result.append(contentsOf: args)
            return result
        case .runtimeFallback(_, let ops, _):
            return ops
        }
    }

    /// Rewrites every SSA `IRValue` operand by applying `transform`.
    mutating func mapOperands(_ transform: (IRValue) -> IRValue) {
        switch self {
        case .constInt32, .constFloat64, .constBool, .constString, .constNull, .constUndefined,
            .constTagged, .param, .guardArrayIteratorIntact, .osrEntry, .stepCheck,
            .jump, .unreachable:
            break
        case .loadEnvVar(let c, let off, let g, let gs, let owner, let id):
            self = .loadEnvVar(
                code: c,
                varOffset: off,
                isGlobal: g,
                globalSlot: gs,
                scopeOwner: owner.map(transform),
                deoptID: id
            )
        case .storeEnvVar(let c, let off, let g, let gs, let val, let owner, let id):
            self = .storeEnvVar(
                code: c,
                varOffset: off,
                isGlobal: g,
                globalSlot: gs,
                value: transform(val),
                scopeOwner: owner.map(transform),
                deoptID: id
            )
        case .phi(var incoming):
            for i in incoming.indices { incoming[i].value = transform(incoming[i].value) }
            self = .phi(incoming)
        case .guardInt32(let a, let id): self = .guardInt32(transform(a), deoptID: id)
        case .guardNumber(let a, let id): self = .guardNumber(transform(a), deoptID: id)
        case .guardBool(let a, let id): self = .guardBool(transform(a), deoptID: id)
        case .guardObject(let a, let id): self = .guardObject(transform(a), deoptID: id)
        case .guardString(let a, let id): self = .guardString(transform(a), deoptID: id)
        case .guardShape(let a, let s, let id): self = .guardShape(transform(a), shapeID: s, deoptID: id)
        case .guardProtoChain(let a, let e, let id):
            self = .guardProtoChain(transform(a), entry: e, deoptID: id)
        case .guardFunction(let a, let c, let id):
            self = .guardFunction(transform(a), expectedCode: c, deoptID: id)
        case .guardNativeDirect(let a, let p, let id):
            self = .guardNativeDirect(transform(a), expectedDirect: p, deoptID: id)
        case .guardDenseArray(let a, let id): self = .guardDenseArray(transform(a), deoptID: id)
        case .guardTypedArray(let a, let k, let id):
            self = .guardTypedArray(transform(a), kind: k, deoptID: id)
        case .guardBounds(let a, let b, let id):
            self = .guardBounds(index: transform(a), length: transform(b), deoptID: id)
        case .guardPristineArrayIter(let a, let id):
            self = .guardPristineArrayIter(transform(a), deoptID: id)
        case .addI32(let a, let b, let id): self = .addI32(transform(a), transform(b), deoptID: id)
        case .subI32(let a, let b, let id): self = .subI32(transform(a), transform(b), deoptID: id)
        case .mulI32(let a, let b, let id): self = .mulI32(transform(a), transform(b), deoptID: id)
        case .addI32Wrap(let a, let b): self = .addI32Wrap(transform(a), transform(b))
        case .subI32Wrap(let a, let b): self = .subI32Wrap(transform(a), transform(b))
        case .mulI32Wrap(let a, let b): self = .mulI32Wrap(transform(a), transform(b))
        case .remI32(let a, let b, let id): self = .remI32(transform(a), transform(b), deoptID: id)
        case .negI32(let a, let id): self = .negI32(transform(a), deoptID: id)
        case .bitAndI32(let a, let b): self = .bitAndI32(transform(a), transform(b))
        case .bitOrI32(let a, let b): self = .bitOrI32(transform(a), transform(b))
        case .bitXorI32(let a, let b): self = .bitXorI32(transform(a), transform(b))
        case .bitNotI32(let a): self = .bitNotI32(transform(a))
        case .shlI32(let a, let b): self = .shlI32(transform(a), transform(b))
        case .shrI32(let a, let b): self = .shrI32(transform(a), transform(b))
        case .ushrI32(let a, let b, let id): self = .ushrI32(transform(a), transform(b), deoptID: id)
        case .ushrI32Raw(let a, let b): self = .ushrI32Raw(transform(a), transform(b))
        case .cmpI32(let op, let a, let b): self = .cmpI32(op, transform(a), transform(b))
        case .addF64(let a, let b): self = .addF64(transform(a), transform(b))
        case .subF64(let a, let b): self = .subF64(transform(a), transform(b))
        case .mulF64(let a, let b): self = .mulF64(transform(a), transform(b))
        case .divF64(let a, let b): self = .divF64(transform(a), transform(b))
        case .remF64(let a, let b): self = .remF64(transform(a), transform(b))
        case .powF64(let a, let b): self = .powF64(transform(a), transform(b))
        case .negF64(let a): self = .negF64(transform(a))
        case .cmpF64(let op, let a, let b): self = .cmpF64(op, transform(a), transform(b))
        case .mathUnaryF64(let k, let a): self = .mathUnaryF64(k, transform(a))
        case .mathBinaryF64(let k, let a, let b):
            self = .mathBinaryF64(k, transform(a), transform(b))
        case .mathClz32(let a): self = .mathClz32(transform(a))
        case .mathImul(let a, let b): self = .mathImul(transform(a), transform(b))
        case .genericAdd(let a, let b, let id):
            self = .genericAdd(transform(a), transform(b), deoptID: id)
        case .genericSub(let a, let b, let id):
            self = .genericSub(transform(a), transform(b), deoptID: id)
        case .genericMul(let a, let b, let id):
            self = .genericMul(transform(a), transform(b), deoptID: id)
        case .genericDiv(let a, let b, let id):
            self = .genericDiv(transform(a), transform(b), deoptID: id)
        case .genericRem(let a, let b, let id):
            self = .genericRem(transform(a), transform(b), deoptID: id)
        case .genericPow(let a, let b, let id):
            self = .genericPow(transform(a), transform(b), deoptID: id)
        case .genericNeg(let a, let id): self = .genericNeg(transform(a), deoptID: id)
        case .genericBitOp(let op, let a, let b, let id):
            self = .genericBitOp(op, transform(a), transform(b), deoptID: id)
        case .genericBitNot(let a, let id): self = .genericBitNot(transform(a), deoptID: id)
        case .genericCmp(let op, let a, let b, let id):
            self = .genericCmp(op, transform(a), transform(b), deoptID: id)
        case .strictEq(let a, let b): self = .strictEq(transform(a), transform(b))
        case .strictNe(let a, let b): self = .strictNe(transform(a), transform(b))
        case .isNullish(let a): self = .isNullish(transform(a))
        case .isUndefined(let a): self = .isUndefined(transform(a))
        case .toNumber(let a, let id): self = .toNumber(transform(a), deoptID: id)
        case .toBool(let a): self = .toBool(transform(a))
        case .logicalNot(let a): self = .logicalNot(transform(a))
        case .boxInt32(let a): self = .boxInt32(transform(a))
        case .boxFloat64(let a): self = .boxFloat64(transform(a))
        case .boxBool(let a): self = .boxBool(transform(a))
        case .boxRawBitsI32(let a): self = .boxRawBitsI32(transform(a))
        case .unboxInt32(let a, let id): self = .unboxInt32(transform(a), deoptID: id)
        case .unboxFloat64(let a, let id): self = .unboxFloat64(transform(a), deoptID: id)
        case .unboxBool(let a, let id): self = .unboxBool(transform(a), deoptID: id)
        case .unboxRawBitsI32(let a, let id): self = .unboxRawBitsI32(transform(a), deoptID: id)
        case .i32ToF64(let a): self = .i32ToF64(transform(a))
        case .f64ToI32(let a, let id): self = .f64ToI32(transform(a), deoptID: id)
        case .f64ToI32Trunc(let a): self = .f64ToI32Trunc(transform(a))
        case .loadOwnSlot(let obj, let slot): self = .loadOwnSlot(object: transform(obj), slot: slot)
        case .loadProtoSlot(let obj, let d, let slot):
            self = .loadProtoSlot(object: transform(obj), depth: d, slot: slot)
        case .loadPolySlot(let obj, let entries, let id):
            self = .loadPolySlot(object: transform(obj), entries: entries, deoptID: id)
        case .checkShape(let obj, let shapeID, let protoShapeID):
            self = .checkShape(object: transform(obj), shapeID: shapeID, protoShapeID: protoShapeID)
        case .loadSuperBase(let fnVal, let id):
            self = .loadSuperBase(function: transform(fnVal), deoptID: id)
        case .storeOwnSlot(let obj, let slot, let val, let shape):
            self = .storeOwnSlot(
                object: transform(obj),
                slot: slot,
                value: transform(val),
                newShapeID: shape
            )
        case .loadDenseElem(let s, let i, let id):
            self = .loadDenseElem(storage: transform(s), index: transform(i), deoptID: id)
        case .storeDenseElem(let s, let i, let v):
            self = .storeDenseElem(storage: transform(s), index: transform(i), value: transform(v))
        case .arrayPush1(let a, let v, let d):
            self = .arrayPush1(array: transform(a), value: transform(v), deoptID: d)
        case .arrayPop(let a, let d):
            self = .arrayPop(array: transform(a), deoptID: d)
        case .loadTypedElem(let s, let i, let k):
            self = .loadTypedElem(storage: transform(s), index: transform(i), kind: k)
        case .storeTypedElem(let s, let i, let v, let k):
            self = .storeTypedElem(storage: transform(s), index: transform(i), value: transform(v), kind: k)
        case .loadArrayLength(let a): self = .loadArrayLength(array: transform(a))
        case .loadArrayStorage(let a): self = .loadArrayStorage(array: transform(a))
        case .loadStringNarrowBytes(let s): self = .loadStringNarrowBytes(string: transform(s))
        case .loadCharCodeFast(let s, let nb, let i):
            self = .loadCharCodeFast(string: transform(s), narrowBytes: transform(nb), index: transform(i))
        case .charFromCode(let u): self = .charFromCode(codeUnit: transform(u))
        case .loadCharCode(let s, let i): self = .loadCharCode(string: transform(s), index: transform(i))
        case .stringLength(let s): self = .stringLength(string: transform(s))
        case .allocArray(let elems, let id):
            self = .allocArray(elems: elems.map(transform), deoptID: id)
        case .iterInit(let s, let id): self = .iterInit(source: transform(s), deoptID: id)
        case .iterNextValue(let it, let idx, let id):
            self = .iterNextValue(iterator: transform(it), indexHint: idx, deoptID: id)
        case .iterRest(let it, let idx, let id):
            self = .iterRest(iterator: transform(it), startIndex: idx, deoptID: id)
        case .iterClose(let it, let id): self = .iterClose(iterator: transform(it), deoptID: id)
        case .iterCloseFast(let it, let nxt, let id):
            self = .iterCloseFast(iterator: transform(it), nextOrPos: transform(nxt), deoptID: id)
        case .callDirect(let c, let cv, let r, let args, let reg, let w, let id):
            self = .callDirect(
                callee: c,
                calleeValue: cv.map(transform),
                receiver: transform(r),
                args: args.map(transform),
                resultReg: reg,
                resumeWord: w,
                deoptID: id
            )
        case .callGeneric(let c, let r, let args, let m, let n, let rc, let reg, let w, let id):
            self = .callGeneric(
                callee: transform(c),
                receiver: transform(r),
                args: args.map(transform),
                isMethod: m,
                nameIndex: n,
                readCacheIndex: rc,
                resultReg: reg,
                resumeWord: w,
                deoptID: id
            )
        case .runtimeFallback(let w, let ops, let id):
            self = .runtimeFallback(bytecodeWord: w, operands: ops.map(transform), deoptID: id)
        case .branch(let cond, let t, let f):
            self = .branch(condition: transform(cond), trueTarget: t, falseTarget: f)
        case .switchI32(let v, let low, let targets, let def):
            self = .switchI32(value: transform(v), low: low, targets: targets, defaultTarget: def)
        case .returnVal(let v): self = .returnVal(transform(v))
        case .throwVal(let v, let id): self = .throwVal(transform(v), deoptID: id)
        }
    }

    /// Rewrites any terminator target block ID matching `oldTarget` to `newTarget`.
    mutating func replaceTarget(from oldTarget: Int, to newTarget: Int) {
        switch self {
        case .jump(let target):
            if target == oldTarget { self = .jump(target: newTarget) }
        case .branch(let cond, let t, let f):
            self = .branch(
                condition: cond,
                trueTarget: t == oldTarget ? newTarget : t,
                falseTarget: f == oldTarget ? newTarget : f
            )
        case .switchI32(let v, let low, var targets, let def):
            for i in targets.indices where targets[i] == oldTarget { targets[i] = newTarget }
            self = .switchI32(
                value: v,
                low: low,
                targets: targets,
                defaultTarget: def == oldTarget ? newTarget : def
            )
        default:
            break
        }
    }

    var shortDescription: String {
        switch self {
        case .constInt32(let c): return "const.i32 \(c)"
        case .constFloat64(let d): return "const.f64 \(d)"
        case .constBool(let b): return "const.bool \(b)"
        case .constString(let s): return "const.str \"\(s)\""
        case .constNull: return "const.null"
        case .constUndefined: return "const.undef"
        case .constTagged(_, let idx): return "const.tagged #\(idx)"
        case .param(let i):
            if i == JSBytecode.thisRegister { return "param this" }
            if i == JSBytecode.functionRegister { return "param fn" }
            return "param \(i)"
        case .phi(let inc):
            let args = inc.map { "[bb\($0.fromBlock): \($0.value)]" }.joined(separator: ", ")
            return "phi \(args)"
        case .guardInt32(let v, let d): return "guardInt32 \(v) deopt#\(d)"
        case .guardNumber(let v, let d): return "guardNumber \(v) deopt#\(d)"
        case .guardBool(let v, let d): return "guardBool \(v) deopt#\(d)"
        case .guardObject(let v, let d): return "guardObject \(v) deopt#\(d)"
        case .guardString(let v, let d): return "guardString \(v) deopt#\(d)"
        case .guardShape(let v, let s, let d): return "guardShape \(v) shape=\(s) deopt#\(d)"
        case .guardProtoChain(let v, let e, let d):
            return "guardProtoChain \(v) shape=\(e.receiverShapeID) depth=\(e.depth) deopt#\(d)"
        case .guardFunction(let v, let c, let d):
            return "guardFunction \(v) code=\(c.name ?? "<anon>") deopt#\(d)"
        case .guardNativeDirect(let v, let p, let d):
            return "guardNativeDirect \(v) fn=0x\(String(p, radix: 16)) deopt#\(d)"
        case .guardDenseArray(let v, let d): return "guardDenseArray \(v) deopt#\(d)"
        case .guardTypedArray(let v, let k, let d): return "guardTypedArray \(v) \(k.rawValue) deopt#\(d)"
        case .guardBounds(let i, let l, let d): return "guardBounds \(i) < \(l) deopt#\(d)"
        case .guardArrayIteratorIntact(let d): return "guardArrayIteratorIntact deopt#\(d)"
        case .guardPristineArrayIter(let a, let d): return "guardPristineArrayIter \(a) deopt#\(d)"
        case .addI32(let a, let b, let d): return "add.i32 \(a), \(b) deopt#\(d)"
        case .subI32(let a, let b, let d): return "sub.i32 \(a), \(b) deopt#\(d)"
        case .mulI32(let a, let b, let d): return "mul.i32 \(a), \(b) deopt#\(d)"
        case .addI32Wrap(let a, let b): return "add.i32.wrap \(a), \(b)"
        case .subI32Wrap(let a, let b): return "sub.i32.wrap \(a), \(b)"
        case .mulI32Wrap(let a, let b): return "mul.i32.wrap \(a), \(b)"
        case .remI32(let a, let b, let d): return "rem.i32 \(a), \(b) deopt#\(d)"
        case .negI32(let a, let d): return "neg.i32 \(a) deopt#\(d)"
        case .bitAndI32(let a, let b): return "and.i32 \(a), \(b)"
        case .bitOrI32(let a, let b): return "or.i32 \(a), \(b)"
        case .bitXorI32(let a, let b): return "xor.i32 \(a), \(b)"
        case .bitNotI32(let a): return "not.i32 \(a)"
        case .shlI32(let a, let b): return "shl.i32 \(a), \(b)"
        case .shrI32(let a, let b): return "shr.i32 \(a), \(b)"
        case .ushrI32(let a, let b, let d): return "ushr.i32 \(a), \(b) deopt#\(d)"
        case .ushrI32Raw(let a, let b): return "ushr.i32.raw \(a), \(b)"
        case .cmpI32(let op, let a, let b): return "cmp.i32 \(a) \(op) \(b)"
        case .addF64(let a, let b): return "add.f64 \(a), \(b)"
        case .subF64(let a, let b): return "sub.f64 \(a), \(b)"
        case .mulF64(let a, let b): return "mul.f64 \(a), \(b)"
        case .divF64(let a, let b): return "div.f64 \(a), \(b)"
        case .remF64(let a, let b): return "rem.f64 \(a), \(b)"
        case .powF64(let a, let b): return "pow.f64 \(a), \(b)"
        case .negF64(let a): return "neg.f64 \(a)"
        case .cmpF64(let op, let a, let b): return "cmp.f64 \(a) \(op) \(b)"
        case .mathUnaryF64(let k, let a): return "math.\(k) \(a)"
        case .mathBinaryF64(let k, let a, let b): return "math.\(k) \(a), \(b)"
        case .mathClz32(let a): return "math.clz32 \(a)"
        case .mathImul(let a, let b): return "math.imul \(a), \(b)"
        case .genericAdd(let a, let b, let d): return "genericAdd \(a), \(b) deopt#\(d)"
        case .genericSub(let a, let b, let d): return "genericSub \(a), \(b) deopt#\(d)"
        case .genericMul(let a, let b, let d): return "genericMul \(a), \(b) deopt#\(d)"
        case .genericDiv(let a, let b, let d): return "genericDiv \(a), \(b) deopt#\(d)"
        case .genericRem(let a, let b, let d): return "genericRem \(a), \(b) deopt#\(d)"
        case .genericPow(let a, let b, let d): return "genericPow \(a), \(b) deopt#\(d)"
        case .genericNeg(let a, let d): return "genericNeg \(a) deopt#\(d)"
        case .genericBitOp(let op, let a, let b, let d): return "genericBit(\(op)) \(a), \(b) deopt#\(d)"
        case .genericBitNot(let a, let d): return "genericBitNot \(a) deopt#\(d)"
        case .genericCmp(let op, let a, let b, let d): return "genericCmp(\(op)) \(a), \(b) deopt#\(d)"
        case .strictEq(let a, let b): return "strictEq \(a), \(b)"
        case .strictNe(let a, let b): return "strictNe \(a), \(b)"
        case .isNullish(let a): return "isNullish \(a)"
        case .isUndefined(let a): return "isUndefined \(a)"
        case .toNumber(let a, let d): return "toNumber \(a) deopt#\(d)"
        case .toBool(let a): return "toBool \(a)"
        case .logicalNot(let a): return "logicalNot \(a)"
        case .boxInt32(let a): return "box.i32 \(a)"
        case .boxFloat64(let a): return "box.f64 \(a)"
        case .boxBool(let a): return "box.bool \(a)"
        case .boxRawBitsI32(let a): return "box.rawBitsI32 \(a)"
        case .unboxInt32(let a, let d): return "unbox.i32 \(a) deopt#\(d)"
        case .unboxFloat64(let a, let d): return "unbox.f64 \(a) deopt#\(d)"
        case .unboxBool(let a, let d): return "unbox.bool \(a) deopt#\(d)"
        case .unboxRawBitsI32(let a, let d): return "unbox.rawBitsI32 \(a) deopt#\(d)"
        case .i32ToF64(let a): return "i32ToF64 \(a)"
        case .f64ToI32(let a, let d): return "f64ToI32 \(a) deopt#\(d)"
        case .f64ToI32Trunc(let a): return "f64ToI32Trunc \(a)"
        case .loadOwnSlot(let o, let s): return "loadOwnSlot \(o)[slot \(s)]"
        case .loadProtoSlot(let o, let d, let s): return "loadProtoSlot \(o)^(\(d))[slot \(s)]"
        case .loadPolySlot(let o, let e, let d):
            let shapes = e.map { "#\($0.receiverShapeID)" }.joined(separator: "|")
            return "loadPolySlot \(o)[\(shapes)] deopt#\(d)"
        case .checkShape(let o, let s, let ps):
            if let ps { return "checkShape \(o) == #\(s)^#\(ps)" }
            return "checkShape \(o) == #\(s)"
        case .loadSuperBase(let f, let d): return "loadSuperBase \(f) deopt#\(d)"
        case .storeOwnSlot(let o, let s, let v, let ns):
            let suffix = ns.map { " -> shape=\($0)" } ?? ""
            return "storeOwnSlot \(o)[slot \(s)] = \(v)\(suffix)"
        case .loadDenseElem(let s, let i, let d): return "loadDenseElem \(s)[\(i)] deopt#\(d)"
        case .storeDenseElem(let s, let i, let v): return "storeDenseElem \(s)[\(i)] = \(v)"
        case .arrayPush1(let a, let v, let d): return "arrayPush1 \(a), \(v) deopt#\(d)"
        case .arrayPop(let a, let d): return "arrayPop \(a) deopt#\(d)"
        case .loadTypedElem(let s, let i, let k): return "loadTypedElem.\(k.rawValue) \(s)[\(i)]"
        case .storeTypedElem(let s, let i, let v, let k):
            return "storeTypedElem.\(k.rawValue) \(s)[\(i)] = \(v)"
        case .loadArrayLength(let a): return "loadArrayLength \(a)"
        case .loadArrayStorage(let a): return "loadArrayStorage \(a)"
        case .loadStringNarrowBytes(let s): return "loadStringNarrowBytes \(s)"
        case .loadCharCodeFast(let s, let nb, let i): return "loadCharCodeFast \(s),\(nb)[\(i)]"
        case .charFromCode(let u): return "charFromCode \(u)"
        case .loadCharCode(let s, let i): return "loadCharCode \(s)[\(i)]"
        case .stringLength(let s): return "stringLength \(s)"
        case .loadEnvVar(_, let off, let g, let gs, let owner, let d):
            let ownStr = owner.map { " owner=\($0)" } ?? ""
            return "loadEnvVar off=\(off) global=\(g) slot=\(gs)\(ownStr) deopt#\(d)"
        case .storeEnvVar(_, let off, let g, let gs, let val, let owner, let d):
            let ownStr = owner.map { " owner=\($0)" } ?? ""
            return "storeEnvVar off=\(off) global=\(g) slot=\(gs)\(ownStr) = \(val) deopt#\(d)"
        case .allocArray(let elems, let d):
            let s = elems.map(\.description).joined(separator: ", ")
            return "allocArray [\(s)] deopt#\(d)"
        case .iterInit(let s, let d): return "iterInit \(s) deopt#\(d)"
        case .iterNextValue(let it, let idx, let d): return "iterNextValue \(it) hint=\(idx) deopt#\(d)"
        case .iterRest(let it, let idx, let d): return "iterRest \(it) start=\(idx) deopt#\(d)"
        case .iterClose(let it, let d): return "iterClose \(it) deopt#\(d)"
        case .iterCloseFast(let it, let nxt, let d):
            return "iterCloseFast \(it), \(nxt) deopt#\(d)"
        case .callDirect(let c, _, let r, let args, _, _, let d):
            let argStr = args.map(\.description).joined(separator: ", ")
            return "callDirect \(c.name ?? "<anon>")(this=\(r), \(argStr)) deopt#\(d)"
        case .callGeneric(let c, let r, let args, let m, _, _, _, _, let d):
            let argStr = args.map(\.description).joined(separator: ", ")
            let kind = m ? "callMethod" : "call"
            return "\(kind) \(c)(this=\(r), \(argStr)) deopt#\(d)"
        case .runtimeFallback(let w, let ops, let d):
            let opStr = ops.map(\.description).joined(separator: ", ")
            return "runtimeFallback @\(w)(\(opStr)) deopt#\(d)"
        case .osrEntry(let w, let regs): return "osrEntry @\(w) regs=\(regs)"
        case .stepCheck(let c, let d): return "stepCheck cost=\(c) deopt#\(d)"
        case .jump(let t): return "jump bb\(t)"
        case .branch(let c, let t, let f): return "branch \(c) ? bb\(t) : bb\(f)"
        case .switchI32(let v, let low, let targets, let def):
            return "switch.i32 \(v) low=\(low) targets=\(targets) default=bb\(def)"
        case .returnVal(let v): return "return \(v)"
        case .throwVal(let v, let d): return "throw \(v) deopt#\(d)"
        case .unreachable: return "unreachable"
        }
    }
}

/// A single SSA instruction in a basic block.
struct IRInstruction {
    var result: IRValue?
    var op: IROp
    /// Source bytecode word in `originCode` (for diagnostics and feedback lookup).
    var bytecodeWord: Int

    init(result: IRValue? = nil, op: IROp, bytecodeWord: Int = 0) {
        self.result = result
        self.op = op
        self.bytecodeWord = bytecodeWord
    }
}

// MARK: - Deopt Snapshots

/// Captures live bytecode virtual registers and nested inline frame chain for deoptimization.
struct IRDeoptSnapshot: Equatable {
    let id: Int
    let calleeCode: JSBytecode
    let resumeWord: Int
    /// Caller register receiving the callee's return value (or `-1` for root frame).
    let resultReg: Int
    /// Parent snapshot ID in `IRFunction.deoptSnapshots` when inside an inlined callee.
    var callerSnapshotID: Int?
    /// Live bytecode virtual register (`-2` = fn, `-1` = this, `0..<regCount` = locals) -> SSA value.
    var liveRegisters: [Int: IRValue]
    /// Nesting depth (`0` for root frame, `1...` for inlined callees).
    var inlineDepth: Int

    static func == (lhs: IRDeoptSnapshot, rhs: IRDeoptSnapshot) -> Bool {
        lhs.id == rhs.id && lhs.calleeCode === rhs.calleeCode && lhs.resumeWord == rhs.resumeWord
            && lhs.resultReg == rhs.resultReg && lhs.callerSnapshotID == rhs.callerSnapshotID
            && lhs.liveRegisters == rhs.liveRegisters && lhs.inlineDepth == rhs.inlineDepth
    }
}

// MARK: - Basic Blocks, Loops & IRFunction

/// Metadata describing a natural loop in the CFG.
struct IRLoopInfo: Equatable, Sendable {
    var headerBlockID: Int
    var preheaderBlockID: Int?
    var latchBlockIDs: [Int]
    var bodyBlockIDs: Set<Int>
    var depth: Int
    var headerBytecodeWord: Int
}

/// A basic block in the SSA CFG.
struct IRBlock {
    let id: Int
    var bytecodeWord: Int
    var instructions: [IRInstruction] = []
    var predecessors: [Int] = []
    var successors: [Int] = []
    var immediateDominator: Int? = nil
    var dominatorChildren: [Int] = []
    var isLoopHeader: Bool = false
    var loopDepth: Int = 0
    var loopHeaderID: Int? = nil
    /// Snapshot captured at the entry of a loop header block (before header instructions),
    /// used by LICM to synthesize preheader deopt snapshots cleanly.
    var entrySnapshotID: Int? = nil
}

/// A compiled Tier-2 SSA function with CFG, dominators, natural loops, and deopt metadata.
struct IRFunction {
    let rootCode: JSBytecode
    var blocks: [IRBlock]
    var values: [IRValue]
    var deoptSnapshots: [IRDeoptSnapshot]
    var loops: [IRLoopInfo] = []
    var inlinedCallCount: Int = 0
    /// Reverse post-order sequence of block IDs from entry block `0`.
    var rpoOrder: [Int] = []
    /// Next unique block ID to allocate when splitting/inserting blocks.
    private var nextBlockID: Int
    /// O(1) cache mapping block ID -> index in `blocks`.
    private var blockIndexByID: [Int: Int]

    init(
        rootCode: JSBytecode,
        blocks: [IRBlock] = [],
        values: [IRValue] = [],
        deoptSnapshots: [IRDeoptSnapshot] = []
    ) {
        self.rootCode = rootCode
        self.blocks = blocks
        self.values = values
        self.deoptSnapshots = deoptSnapshots
        self.nextBlockID = (blocks.map(\.id).max() ?? -1) + 1
        var map: [Int: Int] = [:]
        map.reserveCapacity(blocks.count)
        for (idx, b) in blocks.enumerated() { map[b.id] = idx }
        self.blockIndexByID = map
    }

    mutating func allocateValue(type: IRType) -> IRValue {
        let v = IRValue(id: values.count, type: type)
        values.append(v)
        return v
    }

    mutating func allocateBlock(bytecodeWord: Int) -> Int {
        let id = nextBlockID
        nextBlockID += 1
        blockIndexByID[id] = blocks.count
        blocks.append(IRBlock(id: id, bytecodeWord: bytecodeWord))
        return id
    }

    mutating func addSnapshot(
        calleeCode: JSBytecode,
        resumeWord: Int,
        resultReg: Int = -1,
        callerSnapshotID: Int? = nil,
        liveRegisters: [Int: IRValue],
        inlineDepth: Int = 0
    ) -> Int {
        let id = deoptSnapshots.count
        deoptSnapshots.append(
            IRDeoptSnapshot(
                id: id,
                calleeCode: calleeCode,
                resumeWord: resumeWord,
                resultReg: resultReg,
                callerSnapshotID: callerSnapshotID,
                liveRegisters: liveRegisters,
                inlineDepth: inlineDepth
            )
        )
        return id
    }

    func blockIndex(for id: Int) -> Int? {
        if let idx = blockIndexByID[id], idx < blocks.count, blocks[idx].id == id {
            return idx
        }
        return blocks.firstIndex { $0.id == id }
    }

    func block(for id: Int) -> IRBlock {
        blocks[blockIndex(for: id)!]
    }

    /// Replaces all operand and snapshot uses of `oldID` with `replacement`.
    mutating func replaceAllUses(of oldID: Int, with replacement: IRValue) {
        for bIdx in blocks.indices {
            for iIdx in blocks[bIdx].instructions.indices {
                blocks[bIdx].instructions[iIdx].op.mapOperands { val in
                    val.id == oldID ? replacement : val
                }
            }
        }
        for sIdx in deoptSnapshots.indices {
            for (reg, val) in deoptSnapshots[sIdx].liveRegisters where val.id == oldID {
                deoptSnapshots[sIdx].liveRegisters[reg] = replacement
            }
        }
    }

    /// Applies a batch of value replacements across all instructions and snapshots in one pass.
    mutating func replaceAllUses(mapping: [Int: IRValue]) {
        guard !mapping.isEmpty else { return }
        func resolve(_ v: IRValue) -> IRValue {
            var cur = v
            while let next = mapping[cur.id] { cur = next }
            return cur
        }
        for bIdx in blocks.indices {
            for iIdx in blocks[bIdx].instructions.indices {
                blocks[bIdx].instructions[iIdx].op.mapOperands(resolve)
            }
        }
        for sIdx in deoptSnapshots.indices {
            for (reg, val) in deoptSnapshots[sIdx].liveRegisters {
                let resolved = resolve(val)
                if resolved.id != val.id {
                    deoptSnapshots[sIdx].liveRegisters[reg] = resolved
                }
            }
        }
    }

    /// Synchronizes every `IRValue` operand/result/snapshot type against canonical `values[id].type`.
    mutating func syncValueTypes() {
        for bIdx in blocks.indices {
            for iIdx in blocks[bIdx].instructions.indices {
                if let res = blocks[bIdx].instructions[iIdx].result {
                    blocks[bIdx].instructions[iIdx].result = values[res.id]
                }
                blocks[bIdx].instructions[iIdx].op.mapOperands { val in
                    values[val.id]
                }
            }
        }
        for sIdx in deoptSnapshots.indices {
            for (reg, val) in deoptSnapshots[sIdx].liveRegisters {
                deoptSnapshots[sIdx].liveRegisters[reg] = values[val.id]
            }
        }
    }

    /// Returns `true` iff block `dom` dominates block `node` using current dominator metadata.
    func dominates(_ dom: Int, _ node: Int) -> Bool {
        if dom == node { return true }
        var cur: Int? = node
        var steps = 0
        while let c = cur, steps <= blocks.count {
            if c == dom { return true }
            guard let idx = blockIndex(for: c) else { return false }
            let idom = blocks[idx].immediateDominator
            if idom == c { return false }
            cur = idom
            steps += 1
        }
        return false
    }

    /// Recomputes successors, predecessors, reachability, RPO, Cooper-Harvey-Kennedy dominators,
    /// and natural loop metadata. Removes unreachable blocks cleanly.
    mutating func recomputeCFGAndLoops() {
        guard !blocks.isEmpty else {
            rpoOrder = []
            loops = []
            blockIndexByID = [:]
            return
        }
        let entryID = blocks[0].id
        var idxByID = Dictionary(uniqueKeysWithValues: blocks.enumerated().map { ($1.id, $0) })
        blockIndexByID = idxByID

        // 1. Successors from terminators
        for i in blocks.indices {
            blocks[i].successors = blocks[i].instructions.last?.op.successorTargets ?? []
            blocks[i].predecessors = []
            blocks[i].immediateDominator = nil
            blocks[i].dominatorChildren = []
            blocks[i].isLoopHeader = false
            blocks[i].loopDepth = 0
            blocks[i].loopHeaderID = nil
        }

        // 2. DFS postorder from entry to find reachable blocks & RPO
        var visited = Set<Int>()
        var postOrder: [Int] = []
        func dfs(_ id: Int) {
            guard visited.insert(id).inserted, let idx = idxByID[id] else { return }
            for succ in blocks[idx].successors {
                dfs(succ)
            }
            postOrder.append(id)
        }
        dfs(entryID)
        let rpo = Array(postOrder.reversed())

        // Remove unreachable blocks and trim dead phi incoming edges
        if visited.count < blocks.count {
            blocks.removeAll { !visited.contains($0.id) }
            idxByID = Dictionary(uniqueKeysWithValues: blocks.enumerated().map { ($1.id, $0) })
            blockIndexByID = idxByID
            for i in blocks.indices {
                for j in blocks[i].instructions.indices {
                    if case .phi(let incoming) = blocks[i].instructions[j].op {
                        blocks[i].instructions[j].op = .phi(
                            incoming.filter { visited.contains($0.fromBlock) }
                        )
                    }
                }
            }
        }
        rpoOrder = rpo

        // 3. Predecessors
        for b in blocks {
            for succ in b.successors {
                if let sIdx = idxByID[succ] {
                    blocks[sIdx].predecessors.append(b.id)
                }
            }
        }

        // 4. Cooper-Harvey-Kennedy iterative dominators
        let rpoPos = Dictionary(uniqueKeysWithValues: rpo.enumerated().map { ($1, $0) })
        var idom: [Int: Int] = [entryID: entryID]

        func intersect(_ b1: Int, _ b2: Int) -> Int {
            var f1 = b1
            var f2 = b2
            while f1 != f2 {
                while (rpoPos[f1] ?? Int.max) > (rpoPos[f2] ?? Int.max) {
                    f1 = idom[f1]!
                }
                while (rpoPos[f2] ?? Int.max) > (rpoPos[f1] ?? Int.max) {
                    f2 = idom[f2]!
                }
            }
            return f1
        }

        var changed = true
        while changed {
            changed = false
            for b in rpo where b != entryID {
                let preds = blocks[idxByID[b]!].predecessors
                var newIDom: Int?
                for p in preds where idom[p] != nil {
                    if let cur = newIDom {
                        newIDom = intersect(p, cur)
                    } else {
                        newIDom = p
                    }
                }
                if let newIDom, idom[b] != newIDom {
                    idom[b] = newIDom
                    changed = true
                }
            }
        }

        for b in rpo {
            let idx = idxByID[b]!
            let parent = idom[b]
            blocks[idx].immediateDominator = parent
            if let parent, parent != b, let pIdx = idxByID[parent] {
                blocks[pIdx].dominatorChildren.append(b)
            }
        }

        // 5. Natural loops from dominating backedges (u -> h where h dominates u)
        var loopsByHeader: [Int: (latches: [Int], body: Set<Int>)] = [:]
        for b in rpo {
            let bIdx = idxByID[b]!
            for succ in blocks[bIdx].successors {
                if dominates(succ, b) {
                    var body = loopsByHeader[succ]?.body ?? [succ]
                    var latches = loopsByHeader[succ]?.latches ?? []
                    if !latches.contains(b) { latches.append(b) }
                    if body.insert(b).inserted {
                        var worklist = [b]
                        while let cur = worklist.popLast() {
                            guard let curIdx = idxByID[cur] else { continue }
                            for p in blocks[curIdx].predecessors where body.insert(p).inserted {
                                worklist.append(p)
                            }
                        }
                    }
                    loopsByHeader[succ] = (latches: latches, body: body)
                }
            }
        }

        // Build IRLoopInfo sorted by header RPO
        var computedLoops: [IRLoopInfo] = []
        for (header, info) in loopsByHeader {
            let hIdx = idxByID[header]!
            blocks[hIdx].isLoopHeader = true
            let outsidePreds = blocks[hIdx].predecessors.filter { !info.body.contains($0) }
            let preheader: Int? =
                if outsidePreds.count == 1,
                    let pIdx = idxByID[outsidePreds[0]],
                    blocks[pIdx].successors == [header]
                {
                    outsidePreds[0]
                } else {
                    nil
                }
            computedLoops.append(
                IRLoopInfo(
                    headerBlockID: header,
                    preheaderBlockID: preheader,
                    latchBlockIDs: info.latches,
                    bodyBlockIDs: info.body,
                    depth: 1,
                    headerBytecodeWord: blocks[hIdx].bytecodeWord
                )
            )
        }

        // Compute loop nesting depths and innermost header for each block
        for i in computedLoops.indices {
            let h = computedLoops[i].headerBlockID
            var depth = 0
            for other in computedLoops where other.bodyBlockIDs.contains(h) {
                depth += 1
            }
            computedLoops[i].depth = depth
        }
        computedLoops.sort {
            if $0.depth != $1.depth { return $0.depth < $1.depth }
            return (rpoPos[$0.headerBlockID] ?? 0) < (rpoPos[$1.headerBlockID] ?? 0)
        }

        for i in blocks.indices {
            let bID = blocks[i].id
            var depth = 0
            var innermostHeader: Int?
            var innermostSize = Int.max
            for loop in computedLoops where loop.bodyBlockIDs.contains(bID) {
                depth += 1
                if loop.bodyBlockIDs.count < innermostSize {
                    innermostSize = loop.bodyBlockIDs.count
                    innermostHeader = loop.headerBlockID
                }
            }
            blocks[i].loopDepth = depth
            blocks[i].loopHeaderID = innermostHeader
        }

        loops = computedLoops
    }

    /// Human-readable debug dump of the SSA IR, CFG, loops, and deopt snapshots.
    func dump() -> String {
        var lines: [String] = []
        lines.append(
            "func \(rootCode.name ?? "<anonymous>") (params=\(rootCode.parameterCount), regs=\(rootCode.registerCount), inlined=\(inlinedCallCount)) {"
        )
        for block in blocks {
            let preds = block.predecessors.map { "bb\($0)" }.joined(separator: ", ")
            let idomStr = block.immediateDominator.map { "bb\($0)" } ?? "-"
            let loopTag =
                block.isLoopHeader
                ? " [loopHeader depth=\(block.loopDepth)]"
                : (block.loopDepth > 0 ? " [loopDepth=\(block.loopDepth)]" : "")
            lines.append(
                "  bb\(block.id) (@\(block.bytecodeWord) preds=[\(preds)] idom=\(idomStr))\(loopTag):"
            )
            for inst in block.instructions {
                if let res = inst.result {
                    lines.append("    \(res) = \(inst.op.shortDescription)")
                } else {
                    lines.append("    \(inst.op.shortDescription)")
                }
            }
        }
        if !deoptSnapshots.isEmpty {
            lines.append("  snapshots:")
            for snap in deoptSnapshots {
                let caller = snap.callerSnapshotID.map { "caller=#\($0)" } ?? "root"
                let regs = snap.liveRegisters.keys.sorted().map { reg -> String in
                    let name =
                        reg == JSBytecode.thisRegister
                        ? "this"
                        : (reg == JSBytecode.functionRegister ? "fn" : "r\(reg)")
                    return "\(name)=\(snap.liveRegisters[reg]!)"
                }.joined(separator: ", ")
                lines.append(
                    "    #\(snap.id) [\(snap.calleeCode.name ?? "<anon>") @\(snap.resumeWord) res=r\(snap.resultReg) \(caller) depth=\(snap.inlineDepth)] {\(regs)}"
                )
            }
        }
        lines.append("}")
        return lines.joined(separator: "\n")
    }
}

// MARK: - Bytecode-to-SSA Builder

/// Reasons `Tier2IRBuilder` declines to build Tier-2 SSA IR for a function.
enum Tier2IRRejectReason: Error, Equatable, Sendable, CustomStringConvertible {
    case emptyBytecode
    case invalidBytecode(String)
    case unsupportedFunctionKind(String)
    case unsupportedOpcode(JSOpcode, word: Int)
    case unsupportedExceptionHandler(String)
    case irreducibleControlFlow

    var description: String {
        switch self {
        case .emptyBytecode: return "empty bytecode"
        case .invalidBytecode(let msg): return "invalid bytecode: \(msg)"
        case .unsupportedFunctionKind(let kind): return "unsupported function kind: \(kind)"
        case .unsupportedOpcode(let op, let word): return "unsupported opcode \(op) at word \(word)"
        case .unsupportedExceptionHandler(let msg): return "unsupported exception handler: \(msg)"
        case .irreducibleControlFlow: return "irreducible control flow"
        }
    }
}

/// Converts a verified `JSBytecode` into pruned Tier-2 SSA `IRFunction`.
enum Tier2IRBuilder {
    /// Builds Tier-2 SSA IR from a `JSFunction` (checking for direct `eval` / missing bytecode).
    static func build(
        function: JSFunction,
        feedback: (any Tier2IRFeedback)? = nil
    ) -> Result<IRFunction, Tier2IRRejectReason> {
        if let node = function.node, node.usesDirectEval {
            return .failure(.unsupportedFunctionKind("direct eval"))
        }
        if let closure = function.closure, closure.hasWith {
            return .failure(.unsupportedFunctionKind("with scope"))
        }
        guard let code = function.code?.takeUnretainedValue() else {
            return .failure(.unsupportedFunctionKind("no compiled bytecode"))
        }
        return build(code: code, feedback: feedback)
    }

    /// Builds Tier-2 SSA IR from `JSBytecode` using `JSBytecode.instruction(at:)`.
    static func build(
        code: JSBytecode,
        feedback: (any Tier2IRFeedback)? = nil
    ) -> Result<IRFunction, Tier2IRRejectReason> {
        if code.wordCount == 0 { return .failure(.emptyBytecode) }
        if code.entry.isAsync || code.entry.isGenerator || code.entry.isAsyncGenerator {
            return .failure(.unsupportedFunctionKind("async or generator"))
        }
        if code.entry.takesArguments || code.entry.takesRest || code.entry.forwardsArguments {
            return .failure(.unsupportedFunctionKind("arguments or rest parameters"))
        }
        if code.entry.isDerived {
            return .failure(.unsupportedFunctionKind("derived constructor"))
        }

        // 1. Decode all instructions linearly using `code.instruction(at:)`
        var instructions: [JSInstruction] = []
        var insnIndexAtWord: [Int: Int] = [:]
        var word = 0
        while word < code.wordCount {
            guard let insn = code.instruction(at: word) else {
                return .failure(.invalidBytecode("cannot decode instruction at word \(word)"))
            }
            if isUnsupportedOpcode(insn.opcode) {
                return .failure(.unsupportedOpcode(insn.opcode, word: insn.start))
            }
            insnIndexAtWord[word] = instructions.count
            instructions.append(insn)
            word = insn.end
        }
        guard !instructions.isEmpty else { return .failure(.emptyBytecode) }

        // 2. Identify basic block leaders
        var leaderWords: Set<Int> = [0]
        var backEdgeRanges: [ClosedRange<Int>] = []
        for insn in instructions {
            if let targets = code.targets(of: insn) {
                for t in targets {
                    guard insnIndexAtWord[t] != nil else {
                        return .failure(.invalidBytecode("invalid jump target \(t) from word \(insn.start)"))
                    }
                    leaderWords.insert(t)
                    if t <= insn.start {
                        backEdgeRanges.append(t...insn.start)
                    }
                }
            }
            if isControlFlowOpcode(insn.opcode), insn.end < code.wordCount {
                leaderWords.insert(insn.end)
            }
        }

        // 3. Reject catch/finally handlers that overlap loops (allow `.close` handlers for destructuring
        //    and non-loop catch/finally around non-throwing regions).
        for idx in 0..<code.handlers.count {
            let h = code.handlers.start[idx]
            guard h.kind != .close else { continue }
            let hStart = Int(h.start)
            let hEnd = Int(h.end)
            let hTarget = Int(h.target)
            for loopRange in backEdgeRanges {
                let overlapsRange = hStart <= loopRange.upperBound && hEnd > loopRange.lowerBound
                let targetInLoop = loopRange.contains(hTarget)
                if overlapsRange || targetInLoop {
                    return .failure(
                        .unsupportedExceptionHandler(
                            "\(h.kind) handler \(hStart)..<\(hEnd) overlaps loop \(loopRange)"
                        )
                    )
                }
            }
        }

        // 4. Partition instructions into bytecode basic blocks
        let sortedLeaders = leaderWords.sorted()
        let bcBlockByWord = Dictionary(uniqueKeysWithValues: sortedLeaders.enumerated().map { ($1, $0) })

        struct BCBlock {
            let id: Int
            let startWord: Int
            let instructions: [JSInstruction]
            var successors: [Int]
        }

        var bcBlocks: [BCBlock] = []
        bcBlocks.reserveCapacity(sortedLeaders.count)
        for (bID, startWord) in sortedLeaders.enumerated() {
            let startIdx = insnIndexAtWord[startWord]!
            let endIdx: Int =
                if bID + 1 < sortedLeaders.count {
                    insnIndexAtWord[sortedLeaders[bID + 1]]!
                } else {
                    instructions.count
                }
            let slice = Array(instructions[startIdx..<endIdx])
            let last = slice.last!
            var succs: [Int] = []
            if let targets = code.targets(of: last) {
                for t in targets {
                    let targetBlock = bcBlockByWord[t]!
                    if !succs.contains(targetBlock) { succs.append(targetBlock) }
                }
            }
            if last.opcode.format.continues, last.end < code.wordCount {
                let fallthroughBlock = bcBlockByWord[last.end]!
                if !succs.contains(fallthroughBlock) { succs.append(fallthroughBlock) }
            }
            bcBlocks.append(BCBlock(id: bID, startWord: startWord, instructions: slice, successors: succs))
        }

        // 5. Reachability + RPO + Dominators + Irreducibility check on bytecode CFG
        var visited = Set<Int>()
        var postOrder: [Int] = []
        func dfs(_ b: Int) {
            guard visited.insert(b).inserted else { return }
            for s in bcBlocks[b].successors { dfs(s) }
            postOrder.append(b)
        }
        dfs(0)
        let rpo = Array(postOrder.reversed())
        let rpoPos = Dictionary(uniqueKeysWithValues: rpo.enumerated().map { ($1, $0) })

        // Predecessors among reachable blocks
        var bcPreds: [[Int]] = Array(repeating: [], count: bcBlocks.count)
        for b in rpo {
            for s in bcBlocks[b].successors where visited.contains(s) {
                bcPreds[s].append(b)
            }
        }

        // Cooper-Harvey-Kennedy dominators
        var idom: [Int: Int] = [0: 0]
        func intersect(_ b1: Int, _ b2: Int) -> Int {
            var f1 = b1
            var f2 = b2
            while f1 != f2 {
                while rpoPos[f1]! > rpoPos[f2]! { f1 = idom[f1]! }
                while rpoPos[f2]! > rpoPos[f1]! { f2 = idom[f2]! }
            }
            return f1
        }
        var domChanged = true
        while domChanged {
            domChanged = false
            for b in rpo where b != 0 {
                var newIDom: Int?
                for p in bcPreds[b] where idom[p] != nil {
                    newIDom = newIDom.map { intersect(p, $0) } ?? p
                }
                if let newIDom, idom[b] != newIDom {
                    idom[b] = newIDom
                    domChanged = true
                }
            }
        }

        func bcDominates(_ d: Int, _ n: Int) -> Bool {
            var cur = n
            while true {
                if cur == d { return true }
                let next = idom[cur]!
                if next == cur { return false }
                cur = next
            }
        }

        // Check for irreducible control flow & detect loop headers
        var bcLoopHeaders = Set<Int>()
        for b in rpo {
            for s in bcBlocks[b].successors where visited.contains(s) {
                if rpoPos[s]! <= rpoPos[b]! {
                    if !bcDominates(s, b) {
                        return .failure(.irreducibleControlFlow)
                    }
                    bcLoopHeaders.insert(s)
                }
            }
        }

        // Dominator tree children & dominance frontiers
        var domChildren: [[Int]] = Array(repeating: [], count: bcBlocks.count)
        for b in rpo where b != 0 {
            domChildren[idom[b]!].append(b)
        }
        var domFrontier: [Set<Int>] = Array(repeating: [], count: bcBlocks.count)
        for b in rpo where bcPreds[b].count >= 2 {
            for p in bcPreds[b] {
                var runner = p
                while runner != idom[b]! {
                    domFrontier[runner].insert(b)
                    runner = idom[runner]!
                }
            }
        }

        // 6. Backward bytecode register liveness analysis (for pruned SSA & minimal deopt snapshots)
        var blockUse: [Set<Int>] = Array(repeating: [], count: bcBlocks.count)
        var blockDef: [Set<Int>] = Array(repeating: [], count: bcBlocks.count)
        var allDefBlocks: [Int: Set<Int>] = [:]

        for b in rpo {
            var defined = Set<Int>()
            var used = Set<Int>()
            for insn in bcBlocks[b].instructions {
                let (u, d) = registerUsesAndDefs(of: insn)
                for r in u where !defined.contains(r) { used.insert(r) }
                for r in d {
                    defined.insert(r)
                    allDefBlocks[r, default: []].insert(b)
                }
            }
            blockUse[b] = used
            blockDef[b] = defined
        }

        var liveIn: [Set<Int>] = Array(repeating: [], count: bcBlocks.count)
        var liveOut: [Set<Int>] = Array(repeating: [], count: bcBlocks.count)
        var liveChanged = true
        while liveChanged {
            liveChanged = false
            for b in postOrder {
                var outSet = Set<Int>()
                for s in bcBlocks[b].successors where visited.contains(s) {
                    outSet.formUnion(liveIn[s])
                }
                let inSet = blockUse[b].union(outSet.subtracting(blockDef[b]))
                if outSet != liveOut[b] || inSet != liveIn[b] {
                    liveOut[b] = outSet
                    liveIn[b] = inSet
                    liveChanged = true
                }
            }
        }

        // Per-instruction live-before and live-after register sets
        var insnLiveBefore: [[Set<Int>]] = Array(repeating: [], count: bcBlocks.count)
        var insnLiveAfter: [[Set<Int>]] = Array(repeating: [], count: bcBlocks.count)
        for b in rpo {
            let insns = bcBlocks[b].instructions
            var before = Array(repeating: Set<Int>(), count: insns.count)
            var after = Array(repeating: Set<Int>(), count: insns.count)
            var live = liveOut[b]
            for i in stride(from: insns.count - 1, through: 0, by: -1) {
                after[i] = live
                let (u, d) = registerUsesAndDefs(of: insns[i])
                live.subtract(d)
                live.formUnion(u)
                before[i] = live
            }
            insnLiveBefore[b] = before
            insnLiveAfter[b] = after
        }

        // 7. Compute pruned SSA phi placement
        var phiRegsByBlock: [Int: [Int]] = [:]
        var phiSetByBlock: [Set<Int>] = Array(repeating: [], count: bcBlocks.count)
        for (reg, defBlocks) in allDefBlocks {
            var worklist = Array(defBlocks)
            var inWorklist = defBlocks
            var hasPhi = Set<Int>()
            while let b = worklist.popLast() {
                for df in domFrontier[b] {
                    guard liveIn[df].contains(reg) else { continue }
                    if hasPhi.insert(df).inserted {
                        phiSetByBlock[df].insert(reg)
                        if inWorklist.insert(df).inserted {
                            worklist.append(df)
                        }
                    }
                }
            }
        }
        for b in rpo where !phiSetByBlock[b].isEmpty {
            phiRegsByBlock[b] = phiSetByBlock[b].sorted()
        }

        // 8. Allocate IR blocks (compactly numbered in RPO order so entry is always block 0)
        var fn = IRFunction(rootCode: code)
        var irBlockIDByBC: [Int: Int] = [:]
        for b in rpo {
            irBlockIDByBC[b] = fn.allocateBlock(bytecodeWord: bcBlocks[b].startWord)
        }

        // Pre-allocate phi values for every block
        var phiValueByBlockReg: [Int: [Int: IRValue]] = [:]
        for b in rpo {
            guard let regs = phiRegsByBlock[b] else { continue }
            var map: [Int: IRValue] = [:]
            let irBID = irBlockIDByBC[b]!
            let irBIdx = fn.blockIndex(for: irBID)!
            for reg in regs {
                let phiVal = fn.allocateValue(type: .tagged)
                map[reg] = phiVal
                fn.blocks[irBIdx].instructions.append(
                    IRInstruction(result: phiVal, op: .phi([]), bytecodeWord: bcBlocks[b].startWord)
                )
            }
            phiValueByBlockReg[b] = map
        }

        // 9. Translate blocks in dominator-tree preorder
        var outEnvByBC: [Int: [Int: IRValue]] = [:]
        var blockExitIRID: [Int: Int] = [:]
        var edgePredOverride: [Int: [Int: [Int]]] = [:]
        var edgeOutEnv: [Int: [Int: [Int: IRValue]]] = [:]
        var edgeOutEnvByBC: [Int: [Int: [Int: IRValue]]] = [:]
        var allocArrayValIDs = Set<Int>()
        var iterInitValIDs = Set<Int>()
        var knownDenseArrayValIDs = Set<Int>()
        var knownArrayMethodValIDs: [Int: (isPush: Bool, directPtr: UInt64)] = [:]
        var entryEnv: [Int: IRValue] = [:]

        // Emit entry params & initial undefined for live locals in block 0
        let entryBIdx = fn.blockIndex(for: irBlockIDByBC[0]!)!
        func emitEntry(_ op: IROp, type: IRType) -> IRValue {
            let v = fn.allocateValue(type: type)
            fn.blocks[entryBIdx].instructions.append(IRInstruction(result: v, op: op, bytecodeWord: 0))
            return v
        }
        entryEnv[JSBytecode.functionRegister] = emitEntry(
            .param(index: JSBytecode.functionRegister),
            type: .tagged
        )
        entryEnv[JSBytecode.thisRegister] = emitEntry(.param(index: JSBytecode.thisRegister), type: .tagged)
        for p in 0..<code.parameterCount {
            entryEnv[p] = emitEntry(.param(index: p), type: .tagged)
        }
        let initialUndef = emitEntry(.constUndefined, type: .tagged)
        for r in 0..<code.registerCount where entryEnv[r] == nil {
            entryEnv[r] = initialUndef
        }

        // Walk dom-tree preorder
        var domStack: [Int] = [0]
        while let b = domStack.popLast() {
            // Push children in reverse so they're visited in deterministic order
            for child in domChildren[b].reversed() {
                domStack.append(child)
            }

            let irBID = irBlockIDByBC[b]!
            var curIRBlockID = irBID
            var curIRBlockIdx = fn.blockIndex(for: irBID)!
            var env: [Int: IRValue] =
                if b == 0 {
                    entryEnv
                } else if let domBC = idom[b] {
                    edgeOutEnvByBC[domBC]?[b] ?? outEnvByBC[domBC]!
                } else {
                    entryEnv
                }

            // Bind phis at top of block
            if let phis = phiValueByBlockReg[b] {
                for (reg, phiVal) in phis {
                    env[reg] = phiVal
                }
            }

            // Capture loop-header entry snapshot before translating instructions
            if bcLoopHeaders.contains(b) {
                var liveMap: [Int: IRValue] = [:]
                for reg in liveIn[b] {
                    if let v = env[reg] { liveMap[reg] = v }
                }
                let snapID = fn.addSnapshot(
                    calleeCode: code,
                    resumeWord: bcBlocks[b].startWord,
                    liveRegisters: liveMap
                )
                fn.blocks[curIRBlockIdx].entrySnapshotID = snapID
            }

            // Track per-block iterator `iteratorValue` index hints for `[a, b] = [b, a]`
            var iterHintCount: [Int: Int] = [:]

            func emit(_ op: IROp, type: IRType? = nil, word: Int) -> IRValue? {
                let res = type.map { fn.allocateValue(type: $0) }
                fn.blocks[curIRBlockIdx].instructions.append(
                    IRInstruction(result: res, op: op, bytecodeWord: word)
                )
                return res
            }

            func switchToIRBlock(_ newBID: Int) {
                curIRBlockID = newBID
                curIRBlockIdx = fn.blockIndex(for: newBID)!
            }

            func emitVal(_ op: IROp, type: IRType, word: Int) -> IRValue {
                emit(op, type: type, word: word)!
            }

            func makeSnapshot(at word: Int, live: Set<Int>, env: [Int: IRValue]) -> Int {
                var liveMap: [Int: IRValue] = [:]
                for reg in live {
                    if let v = env[reg] { liveMap[reg] = v }
                }
                return fn.addSnapshot(calleeCode: code, resumeWord: word, liveRegisters: liveMap)
            }

            func regOf(_ operandWord: Int32) -> Int {
                JSBytecode.value(ofOperand: operandWord)!
            }

            func readReg(_ reg: Int) -> IRValue {
                env[reg] ?? initialUndef
            }

            func emitConstant(_ value: JSValue, constantIndex: Int?, word: Int) -> IRValue {
                switch value {
                case .number(let d):
                    if let i = exactInt32(d) {
                        let raw = emitVal(.constInt32(i), type: .int32, word: word)
                        return emitVal(.boxInt32(raw), type: .tagged, word: word)
                    } else {
                        let raw = emitVal(.constFloat64(d), type: .float64, word: word)
                        return emitVal(.boxFloat64(raw), type: .tagged, word: word)
                    }
                case .boolean(let flag):
                    let raw = emitVal(.constBool(flag), type: .bool, word: word)
                    return emitVal(.boxBool(raw), type: .tagged, word: word)
                case .string(let s):
                    return emitVal(.constString(s.text), type: .string, word: word)
                case .null:
                    return emitVal(.constNull, type: .tagged, word: word)
                case .undefined:
                    return emitVal(.constUndefined, type: .tagged, word: word)
                default:
                    return emitVal(
                        .constTagged(code: code, constantIndex: constantIndex ?? 0),
                        type: .tagged,
                        word: word
                    )
                }
            }

            func emitNumberConstantValue(_ operandWord: Int32, word: Int) -> (boxed: IRValue, raw: Double) {
                let cIdx = JSBytecode.value(ofOperand: operandWord)!
                let val = code.constants[cIdx]
                let d: Double = if case .number(let num) = val { num } else { .nan }
                return (emitConstant(val, constantIndex: cIdx, word: word), d)
            }

            func lowerBinaryArith(
                _ kind: BinaryArithKind,
                lhs: IRValue,
                rhs: IRValue,
                word: Int,
                deoptID: Int
            ) -> IRValue {
                let mask = feedback?.observedTypes(at: word) ?? []
                switch kind {
                case .add, .sub, .mul, .rem:
                    if mask.isOnlyInt32 {
                        _ = emit(.guardInt32(lhs, deoptID: deoptID), word: word)
                        _ = emit(.guardInt32(rhs, deoptID: deoptID), word: word)
                        let l = emitVal(.unboxInt32(lhs, deoptID: deoptID), type: .int32, word: word)
                        let r = emitVal(.unboxInt32(rhs, deoptID: deoptID), type: .int32, word: word)
                        let op: IROp =
                            switch kind {
                            case .add: .addI32(l, r, deoptID: deoptID)
                            case .sub: .subI32(l, r, deoptID: deoptID)
                            case .mul: .mulI32(l, r, deoptID: deoptID)
                            case .rem: .remI32(l, r, deoptID: deoptID)
                            default: unreachableCase()
                            }
                        let res = emitVal(op, type: .int32, word: word)
                        return emitVal(.boxInt32(res), type: .tagged, word: word)
                    } else if mask.isOnlyNumber {
                        _ = emit(.guardNumber(lhs, deoptID: deoptID), word: word)
                        _ = emit(.guardNumber(rhs, deoptID: deoptID), word: word)
                        let l = emitVal(.unboxFloat64(lhs, deoptID: deoptID), type: .float64, word: word)
                        let r = emitVal(.unboxFloat64(rhs, deoptID: deoptID), type: .float64, word: word)
                        let op: IROp =
                            switch kind {
                            case .add: .addF64(l, r)
                            case .sub: .subF64(l, r)
                            case .mul: .mulF64(l, r)
                            case .rem: .remF64(l, r)
                            default: unreachableCase()
                            }
                        let res = emitVal(op, type: .float64, word: word)
                        return emitVal(.boxFloat64(res), type: .tagged, word: word)
                    } else {
                        let op: IROp =
                            switch kind {
                            case .add: .genericAdd(lhs, rhs, deoptID: deoptID)
                            case .sub: .genericSub(lhs, rhs, deoptID: deoptID)
                            case .mul: .genericMul(lhs, rhs, deoptID: deoptID)
                            case .rem: .genericRem(lhs, rhs, deoptID: deoptID)
                            default: unreachableCase()
                            }
                        return emitVal(op, type: .tagged, word: word)
                    }
                case .div, .pow:
                    if mask.isOnlyNumber {
                        _ = emit(.guardNumber(lhs, deoptID: deoptID), word: word)
                        _ = emit(.guardNumber(rhs, deoptID: deoptID), word: word)
                        let l = emitVal(.unboxFloat64(lhs, deoptID: deoptID), type: .float64, word: word)
                        let r = emitVal(.unboxFloat64(rhs, deoptID: deoptID), type: .float64, word: word)
                        let op: IROp = kind == .div ? .divF64(l, r) : .powF64(l, r)
                        let res = emitVal(op, type: .float64, word: word)
                        return emitVal(.boxFloat64(res), type: .tagged, word: word)
                    } else {
                        let op: IROp =
                            kind == .div
                            ? .genericDiv(lhs, rhs, deoptID: deoptID)
                            : .genericPow(lhs, rhs, deoptID: deoptID)
                        return emitVal(op, type: .tagged, word: word)
                    }
                }
            }

            func lowerBitwise(
                _ bitOp: IRBitwiseOp,
                lhs: IRValue,
                rhs: IRValue,
                word: Int,
                deoptID: Int
            ) -> IRValue {
                let mask = feedback?.observedTypes(at: word) ?? []
                if mask.isOnlyInt32 {
                    _ = emit(.guardInt32(lhs, deoptID: deoptID), word: word)
                    _ = emit(.guardInt32(rhs, deoptID: deoptID), word: word)
                    let l = emitVal(.unboxInt32(lhs, deoptID: deoptID), type: .int32, word: word)
                    let r = emitVal(.unboxInt32(rhs, deoptID: deoptID), type: .int32, word: word)
                    let res = emitVal(makeBitI32Op(bitOp, l, r, deoptID: deoptID), type: .int32, word: word)
                    return emitVal(.boxInt32(res), type: .tagged, word: word)
                } else if mask.isOnlyNumber {
                    _ = emit(.guardNumber(lhs, deoptID: deoptID), word: word)
                    _ = emit(.guardNumber(rhs, deoptID: deoptID), word: word)
                    let lf = emitVal(.unboxFloat64(lhs, deoptID: deoptID), type: .float64, word: word)
                    let rf = emitVal(.unboxFloat64(rhs, deoptID: deoptID), type: .float64, word: word)
                    let l = emitVal(.f64ToI32Trunc(lf), type: .int32, word: word)
                    let r = emitVal(.f64ToI32Trunc(rf), type: .int32, word: word)
                    let res = emitVal(makeBitI32Op(bitOp, l, r, deoptID: deoptID), type: .int32, word: word)
                    return emitVal(.boxInt32(res), type: .tagged, word: word)
                } else {
                    return emitVal(
                        .genericBitOp(bitOp, lhs, rhs, deoptID: deoptID),
                        type: .tagged,
                        word: word
                    )
                }
            }

            func lowerCompare(
                _ cmpOp: IRCompareOp,
                lhs: IRValue,
                rhs: IRValue,
                word: Int,
                deoptID: Int
            ) -> IRValue {
                let mask = feedback?.observedTypes(at: word) ?? []
                if mask.isOnlyInt32 {
                    _ = emit(.guardInt32(lhs, deoptID: deoptID), word: word)
                    _ = emit(.guardInt32(rhs, deoptID: deoptID), word: word)
                    let l = emitVal(.unboxInt32(lhs, deoptID: deoptID), type: .int32, word: word)
                    let r = emitVal(.unboxInt32(rhs, deoptID: deoptID), type: .int32, word: word)
                    return emitVal(.cmpI32(cmpOp, l, r), type: .bool, word: word)
                } else if mask.isOnlyNumber {
                    _ = emit(.guardNumber(lhs, deoptID: deoptID), word: word)
                    _ = emit(.guardNumber(rhs, deoptID: deoptID), word: word)
                    let l = emitVal(.unboxFloat64(lhs, deoptID: deoptID), type: .float64, word: word)
                    let r = emitVal(.unboxFloat64(rhs, deoptID: deoptID), type: .float64, word: word)
                    return emitVal(.cmpF64(cmpOp, l, r), type: .bool, word: word)
                } else if cmpOp == .eq {
                    return emitVal(.strictEq(lhs, rhs), type: .bool, word: word)
                } else if cmpOp == .ne {
                    return emitVal(.strictNe(lhs, rhs), type: .bool, word: word)
                } else {
                    return emitVal(.genericCmp(cmpOp, lhs, rhs, deoptID: deoptID), type: .bool, word: word)
                }
            }

            var blockTerminated = false
            let blockInsns = bcBlocks[b].instructions
            for (iIdx, insn) in blockInsns.enumerated() {
                let w = insn.start
                let live = insnLiveBefore[b][iIdx]
                let ops = insn.operands

                switch insn.opcode {
                // MARK: Moves & Constants
                case .loadConstant:
                    let dst = regOf(ops[0].word)
                    let cIdx = JSBytecode.value(ofOperand: ops[1].word)!
                    env[dst] = emitConstant(code.constants[cIdx], constantIndex: cIdx, word: w)
                case .loadUndefined:
                    env[regOf(ops[0].word)] = emitVal(.constUndefined, type: .tagged, word: w)
                case .loadNull:
                    env[regOf(ops[0].word)] = emitVal(.constNull, type: .tagged, word: w)
                case .loadTrue:
                    let raw = emitVal(.constBool(true), type: .bool, word: w)
                    env[regOf(ops[0].word)] = emitVal(.boxBool(raw), type: .tagged, word: w)
                case .loadFalse:
                    let raw = emitVal(.constBool(false), type: .bool, word: w)
                    env[regOf(ops[0].word)] = emitVal(.boxBool(raw), type: .tagged, word: w)
                case .move:
                    env[regOf(ops[0].word)] = readReg(regOf(ops[1].word))

                // MARK: Arithmetic
                case .add, .subtract, .multiply, .divide, .remainder, .power:
                    let dst = regOf(ops[0].word)
                    let lhs = readReg(regOf(ops[1].word))
                    let rhs = readReg(regOf(ops[2].word))
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let kind: BinaryArithKind =
                        switch insn.opcode {
                        case .add: .add
                        case .subtract: .sub
                        case .multiply: .mul
                        case .divide: .div
                        case .remainder: .rem
                        default: .pow
                        }
                    env[dst] = lowerBinaryArith(kind, lhs: lhs, rhs: rhs, word: w, deoptID: deoptID)

                case .addNumber, .subtractNumber, .multiplyNumber, .divideNumber, .remainderNumber:
                    let dst = regOf(ops[0].word)
                    let lhs = readReg(regOf(ops[1].word))
                    let (rhs, _) = emitNumberConstantValue(ops[2].word, word: w)
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let kind: BinaryArithKind =
                        switch insn.opcode {
                        case .addNumber: .add
                        case .subtractNumber: .sub
                        case .multiplyNumber: .mul
                        case .divideNumber: .div
                        default: .rem
                        }
                    env[dst] = lowerBinaryArith(kind, lhs: lhs, rhs: rhs, word: w, deoptID: deoptID)

                case .bitwiseAnd, .bitwiseOr, .bitwiseXor, .leftShift, .rightShift, .unsignedRightShift:
                    let dst = regOf(ops[0].word)
                    let lhs = readReg(regOf(ops[1].word))
                    let rhs = readReg(regOf(ops[2].word))
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    env[dst] = lowerBitwise(
                        bitOpFor(insn.opcode),
                        lhs: lhs,
                        rhs: rhs,
                        word: w,
                        deoptID: deoptID
                    )

                case .bitwiseAndNumber, .bitwiseOrNumber, .bitwiseXorNumber,
                    .leftShiftNumber, .rightShiftNumber, .unsignedRightShiftNumber:
                    let dst = regOf(ops[0].word)
                    let lhs = readReg(regOf(ops[1].word))
                    let (rhs, _) = emitNumberConstantValue(ops[2].word, word: w)
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    env[dst] = lowerBitwise(
                        bitOpFor(insn.opcode),
                        lhs: lhs,
                        rhs: rhs,
                        word: w,
                        deoptID: deoptID
                    )

                case .negate:
                    let dst = regOf(ops[0].word)
                    let src = readReg(regOf(ops[1].word))
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let mask = feedback?.observedTypes(at: w) ?? []
                    if mask.isOnlyInt32 {
                        _ = emit(.guardInt32(src, deoptID: deoptID), word: w)
                        let raw = emitVal(.unboxInt32(src, deoptID: deoptID), type: .int32, word: w)
                        let neg = emitVal(.negI32(raw, deoptID: deoptID), type: .int32, word: w)
                        env[dst] = emitVal(.boxInt32(neg), type: .tagged, word: w)
                    } else if mask.isOnlyNumber {
                        _ = emit(.guardNumber(src, deoptID: deoptID), word: w)
                        let raw = emitVal(.unboxFloat64(src, deoptID: deoptID), type: .float64, word: w)
                        let neg = emitVal(.negF64(raw), type: .float64, word: w)
                        env[dst] = emitVal(.boxFloat64(neg), type: .tagged, word: w)
                    } else {
                        env[dst] = emitVal(.genericNeg(src, deoptID: deoptID), type: .tagged, word: w)
                    }

                case .bitwiseNot:
                    let dst = regOf(ops[0].word)
                    let src = readReg(regOf(ops[1].word))
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let mask = feedback?.observedTypes(at: w) ?? []
                    if mask.isOnlyInt32 {
                        _ = emit(.guardInt32(src, deoptID: deoptID), word: w)
                        let raw = emitVal(.unboxInt32(src, deoptID: deoptID), type: .int32, word: w)
                        let inv = emitVal(.bitNotI32(raw), type: .int32, word: w)
                        env[dst] = emitVal(.boxInt32(inv), type: .tagged, word: w)
                    } else {
                        env[dst] = emitVal(.genericBitNot(src, deoptID: deoptID), type: .tagged, word: w)
                    }

                case .not:
                    let dst = regOf(ops[0].word)
                    let src = readReg(regOf(ops[1].word))
                    let bVal = emitVal(.toBool(src), type: .bool, word: w)
                    let inv = emitVal(.logicalNot(bVal), type: .bool, word: w)
                    env[dst] = emitVal(.boxBool(inv), type: .tagged, word: w)

                case .toNumber, .toNumeric:
                    let dst = regOf(ops[0].word)
                    let src = readReg(regOf(ops[1].word))
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let mask = feedback?.observedTypes(at: w) ?? []
                    if mask.isOnlyNumber {
                        _ = emit(.guardNumber(src, deoptID: deoptID), word: w)
                        env[dst] = src
                    } else {
                        env[dst] = emitVal(.toNumber(src, deoptID: deoptID), type: .tagged, word: w)
                    }

                case .increment, .decrement:
                    let reg = regOf(ops[0].word)
                    let cur = readReg(reg)
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let mask = feedback?.observedTypes(at: w) ?? []
                    if !mask.isEmpty && !mask.isOnlyNumber {
                        // BigInt or non-numeric increment/decrement (e.g. `1n++` -> `2n`, not `1n + 1`).
                        env[reg] = emitVal(
                            .runtimeFallback(bytecodeWord: w, operands: [cur], deoptID: deoptID),
                            type: .tagged,
                            word: w
                        )
                    } else {
                        let one = emitVal(.constInt32(1), type: .int32, word: w)
                        let boxedOne = emitVal(.boxInt32(one), type: .tagged, word: w)
                        let kind: BinaryArithKind = insn.opcode == .increment ? .add : .sub
                        env[reg] = lowerBinaryArith(kind, lhs: cur, rhs: boxedOne, word: w, deoptID: deoptID)
                    }

                case .postIncrement, .postDecrement:
                    let dst = regOf(ops[0].word)
                    let reg = regOf(ops[1].word)
                    let cur = readReg(reg)
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let mask = feedback?.observedTypes(at: w) ?? []
                    if !mask.isEmpty && !mask.isOnlyNumber {
                        let res = emitVal(
                            .runtimeFallback(bytecodeWord: w, operands: [cur], deoptID: deoptID),
                            type: .tagged,
                            word: w
                        )
                        env[dst] = res
                        env[reg] = res
                    } else {
                        let oldNum: IRValue
                        if mask.isOnlyNumber {
                            _ = emit(.guardNumber(cur, deoptID: deoptID), word: w)
                            oldNum = cur
                        } else {
                            oldNum = emitVal(.toNumber(cur, deoptID: deoptID), type: .tagged, word: w)
                        }
                        let one = emitVal(.constInt32(1), type: .int32, word: w)
                        let boxedOne = emitVal(.boxInt32(one), type: .tagged, word: w)
                        let kind: BinaryArithKind = insn.opcode == .postIncrement ? .add : .sub
                        let updated = lowerBinaryArith(
                            kind,
                            lhs: oldNum,
                            rhs: boxedOne,
                            word: w,
                            deoptID: deoptID
                        )
                        env[reg] = updated
                        env[dst] = oldNum
                    }

                // MARK: Comparisons
                case .less, .greater, .lessOrEqual, .greaterOrEqual, .strictlyEqual, .strictlyNotEqual:
                    let dst = regOf(ops[0].word)
                    let lhs = readReg(regOf(ops[1].word))
                    let rhs = readReg(regOf(ops[2].word))
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let cmpBool = lowerCompare(
                        cmpOpFor(insn.opcode),
                        lhs: lhs,
                        rhs: rhs,
                        word: w,
                        deoptID: deoptID
                    )
                    env[dst] = emitVal(.boxBool(cmpBool), type: .tagged, word: w)

                // MARK: Branches & Control Flow
                case .jump:
                    let targetIR = irBlockIDByBC[bcBlockByWord[w + Int(ops[0].word)]!]!
                    _ = emit(.jump(target: targetIR), word: w)
                    blockTerminated = true

                case .loop:
                    let targetIR = irBlockIDByBC[bcBlockByWord[w + Int(ops[0].word)]!]!
                    let cost = Int(ops[1].word)
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    _ = emit(.stepCheck(cost: cost, deoptID: deoptID), word: w)
                    _ = emit(.jump(target: targetIR), word: w)
                    blockTerminated = true

                case .jumpIfTrue, .jumpIfFalse, .jumpIfNullish, .jumpIfNotNullish, .jumpIfNotUndefined:
                    let src = readReg(regOf(ops[0].word))
                    let targetIR = irBlockIDByBC[bcBlockByWord[w + Int(ops[1].word)]!]!
                    let fallIR = irBlockIDByBC[bcBlockByWord[insn.end]!]!
                    switch insn.opcode {
                    case .jumpIfTrue:
                        let c = emitVal(.toBool(src), type: .bool, word: w)
                        _ = emit(.branch(condition: c, trueTarget: targetIR, falseTarget: fallIR), word: w)
                    case .jumpIfFalse:
                        let c = emitVal(.toBool(src), type: .bool, word: w)
                        _ = emit(.branch(condition: c, trueTarget: fallIR, falseTarget: targetIR), word: w)
                    case .jumpIfNullish:
                        let c = emitVal(.isNullish(src), type: .bool, word: w)
                        _ = emit(.branch(condition: c, trueTarget: targetIR, falseTarget: fallIR), word: w)
                    case .jumpIfNotNullish:
                        let c = emitVal(.isNullish(src), type: .bool, word: w)
                        _ = emit(.branch(condition: c, trueTarget: fallIR, falseTarget: targetIR), word: w)
                    case .jumpIfNotUndefined:
                        let c = emitVal(.isUndefined(src), type: .bool, word: w)
                        _ = emit(.branch(condition: c, trueTarget: fallIR, falseTarget: targetIR), word: w)
                    default: break
                    }
                    blockTerminated = true

                case .jumpIfLess, .jumpIfNotLess, .jumpIfGreater, .jumpIfNotGreater,
                    .jumpIfLessOrEqual, .jumpIfNotLessOrEqual, .jumpIfGreaterOrEqual,
                    .jumpIfNotGreaterOrEqual, .jumpIfStrictlyEqual, .jumpIfStrictlyNotEqual:
                    let lhs = readReg(regOf(ops[0].word))
                    let rhs = readReg(regOf(ops[1].word))
                    let targetIR = irBlockIDByBC[bcBlockByWord[w + Int(ops[2].word)]!]!
                    let fallIR = irBlockIDByBC[bcBlockByWord[insn.end]!]!
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let (cmpOp, negated) = branchCompareInfo(insn.opcode)
                    let cond = lowerCompare(cmpOp, lhs: lhs, rhs: rhs, word: w, deoptID: deoptID)
                    if negated {
                        _ = emit(.branch(condition: cond, trueTarget: fallIR, falseTarget: targetIR), word: w)
                    } else {
                        _ = emit(.branch(condition: cond, trueTarget: targetIR, falseTarget: fallIR), word: w)
                    }
                    blockTerminated = true

                case .jumpIfLessNumber, .jumpIfNotLessNumber, .jumpIfGreaterNumber,
                    .jumpIfNotGreaterNumber, .jumpIfLessOrEqualNumber, .jumpIfNotLessOrEqualNumber,
                    .jumpIfGreaterOrEqualNumber, .jumpIfNotGreaterOrEqualNumber,
                    .jumpIfStrictlyEqualNumber, .jumpIfStrictlyNotEqualNumber:
                    let lhs = readReg(regOf(ops[0].word))
                    let (rhs, _) = emitNumberConstantValue(ops[1].word, word: w)
                    let targetIR = irBlockIDByBC[bcBlockByWord[w + Int(ops[2].word)]!]!
                    let fallIR = irBlockIDByBC[bcBlockByWord[insn.end]!]!
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let (cmpOp, negated) = branchCompareInfo(insn.opcode)
                    let cond = lowerCompare(cmpOp, lhs: lhs, rhs: rhs, word: w, deoptID: deoptID)
                    if negated {
                        _ = emit(.branch(condition: cond, trueTarget: fallIR, falseTarget: targetIR), word: w)
                    } else {
                        _ = emit(.branch(condition: cond, trueTarget: targetIR, falseTarget: fallIR), word: w)
                    }
                    blockTerminated = true

                case .switchInteger:
                    let src = readReg(regOf(ops[0].word))
                    let tableStart = Int(ops[1].word)
                    let low = code.jumpTables.start[tableStart]
                    let count = Int(code.jumpTables.start[tableStart + 1])
                    let defWord = w + Int(code.jumpTables.start[tableStart + 2])
                    let defIR = irBlockIDByBC[bcBlockByWord[defWord]!]!
                    var targets: [Int] = []
                    targets.reserveCapacity(count)
                    for k in 0..<count {
                        let tWord = w + Int(code.jumpTables.start[tableStart + 3 + k])
                        targets.append(irBlockIDByBC[bcBlockByWord[tWord]!]!)
                    }
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    _ = emit(.guardInt32(src, deoptID: deoptID), word: w)
                    let unboxed = emitVal(.unboxInt32(src, deoptID: deoptID), type: .int32, word: w)
                    _ = emit(
                        .switchI32(value: unboxed, low: low, targets: targets, defaultTarget: defIR),
                        word: w
                    )
                    blockTerminated = true

                case .switchNumber:
                    let src = readReg(regOf(ops[0].word))
                    let tableStart = Int(ops[1].word)
                    let count = Int(code.jumpTables.start[tableStart])
                    let defWord = w + Int(code.jumpTables.start[tableStart + 1])
                    let defIR = irBlockIDByBC[bcBlockByWord[defWord]!]!
                    if count == 0 {
                        _ = emit(.jump(target: defIR), word: w)
                    } else {
                        var curBID = curIRBlockID
                        var curBIdx = curIRBlockIdx
                        for k in 0..<count {
                            let base = tableStart + 2 + k * 3
                            let lo = UInt64(UInt32(bitPattern: code.jumpTables.start[base]))
                            let hi = UInt64(UInt32(bitPattern: code.jumpTables.start[base + 1]))
                            let d = Double(bitPattern: lo | (hi << 32))
                            let tWord = w + Int(code.jumpTables.start[base + 2])
                            let tBC = bcBlockByWord[tWord]!
                            let tIR = irBlockIDByBC[tBC]!
                            let nextIR = (k + 1 < count) ? fn.allocateBlock(bytecodeWord: w) : defIR
                            edgePredOverride[b, default: [:]][tBC, default: []].append(curBID)
                            if k + 1 == count {
                                let defBC = bcBlockByWord[defWord]!
                                edgePredOverride[b, default: [:]][defBC, default: []].append(curBID)
                            }
                            let cmpConst: IRValue
                            if let i32 = exactInt32(d) {
                                let raw = fn.allocateValue(type: .int32)
                                fn.blocks[curBIdx].instructions.append(
                                    IRInstruction(result: raw, op: .constInt32(i32), bytecodeWord: w)
                                )
                                cmpConst = fn.allocateValue(type: .tagged)
                                fn.blocks[curBIdx].instructions.append(
                                    IRInstruction(result: cmpConst, op: .boxInt32(raw), bytecodeWord: w)
                                )
                            } else {
                                let raw = fn.allocateValue(type: .float64)
                                fn.blocks[curBIdx].instructions.append(
                                    IRInstruction(result: raw, op: .constFloat64(d), bytecodeWord: w)
                                )
                                cmpConst = fn.allocateValue(type: .tagged)
                                fn.blocks[curBIdx].instructions.append(
                                    IRInstruction(result: cmpConst, op: .boxFloat64(raw), bytecodeWord: w)
                                )
                            }
                            let eq = fn.allocateValue(type: .bool)
                            fn.blocks[curBIdx].instructions.append(
                                IRInstruction(result: eq, op: .strictEq(src, cmpConst), bytecodeWord: w)
                            )
                            fn.blocks[curBIdx].instructions.append(
                                IRInstruction(
                                    op: .branch(condition: eq, trueTarget: tIR, falseTarget: nextIR),
                                    bytecodeWord: w
                                )
                            )
                            if k + 1 < count {
                                curBID = nextIR
                                curBIdx = fn.blockIndex(for: nextIR)!
                            }
                        }
                    }
                    blockTerminated = true

                // MARK: Property & Element Access
                case .getNamed:
                    let dst = regOf(ops[0].word)
                    let obj = readReg(regOf(ops[1].word))
                    let cacheIdx = Int(ops[3].word) / MemoryLayout<JSReadCache>.stride
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    if let entry = feedback?.monomorphicReadEntry(at: cacheIdx) {
                        switch entry.kind {
                        case .absent:
                            _ = emit(.guardProtoChain(obj, entry: entry, deoptID: deoptID), word: w)
                            env[dst] = emitVal(.constUndefined, type: .tagged, word: w)
                        case .getter:
                            if let getterCode = feedback?.monomorphicCallee(at: w) {
                                if entry.depth == 0 {
                                    _ = emit(
                                        .guardShape(obj, shapeID: entry.receiverShapeID, deoptID: deoptID),
                                        word: w
                                    )
                                } else {
                                    _ = emit(.guardProtoChain(obj, entry: entry, deoptID: deoptID), word: w)
                                }
                                let getterVal =
                                    entry.depth == 0
                                    ? emitVal(
                                        .loadOwnSlot(object: obj, slot: entry.slot),
                                        type: .tagged,
                                        word: w
                                    )
                                    : emitVal(
                                        .loadProtoSlot(object: obj, depth: entry.depth, slot: entry.slot),
                                        type: .tagged,
                                        word: w
                                    )
                                _ = emit(
                                    .guardFunction(getterVal, expectedCode: getterCode, deoptID: deoptID),
                                    word: w
                                )
                                env[dst] = emitVal(
                                    .callDirect(
                                        callee: getterCode,
                                        calleeValue: getterVal,
                                        receiver: obj,
                                        args: [],
                                        resultReg: dst,
                                        resumeWord: insn.end,
                                        deoptID: deoptID
                                    ),
                                    type: .tagged,
                                    word: w
                                )
                            } else {
                                env[dst] = emitVal(
                                    .runtimeFallback(bytecodeWord: w, operands: [obj], deoptID: deoptID),
                                    type: .tagged,
                                    word: w
                                )
                            }
                        case .data:
                            if entry.depth == 0 {
                                _ = emit(
                                    .guardShape(obj, shapeID: entry.receiverShapeID, deoptID: deoptID),
                                    word: w
                                )
                                env[dst] = emitVal(
                                    .loadOwnSlot(object: obj, slot: entry.slot),
                                    type: .tagged,
                                    word: w
                                )
                            } else {
                                _ = emit(.guardProtoChain(obj, entry: entry, deoptID: deoptID), word: w)
                                let loaded = emitVal(
                                    .loadProtoSlot(object: obj, depth: entry.depth, slot: entry.slot),
                                    type: .tagged,
                                    word: w
                                )
                                env[dst] = loaded
                                let propName = code.names[ops[2].word].pointee.text.text
                                if propName == "push" || propName == "pop",
                                    let arrInfo = feedback?.monomorphicArrayIntrinsic(
                                        at: w,
                                        cacheIndex: cacheIdx,
                                        propName: propName
                                    )
                                {
                                    knownArrayMethodValIDs[loaded.id] = arrInfo
                                }
                            }
                        }
                    } else if let getterCode = feedback?.monomorphicCallee(at: w),
                        let rc = feedback?.monomorphicReadCache(at: cacheIdx)
                    {
                        _ = emit(.guardShape(obj, shapeID: rc.shapeID, deoptID: deoptID), word: w)
                        env[dst] = emitVal(
                            .callDirect(
                                callee: getterCode,
                                calleeValue: nil,
                                receiver: obj,
                                args: [],
                                resultReg: dst,
                                resumeWord: insn.end,
                                deoptID: deoptID
                            ),
                            type: .tagged,
                            word: w
                        )
                    } else if let polyEntries = feedback?.polymorphicReadEntries(at: cacheIdx),
                        polyEntries.count >= 2 && polyEntries.count <= 4,
                        polyEntries.allSatisfy({ $0.kind == .data || $0.kind == .absent })
                    {
                        env[dst] = emitVal(
                            .loadPolySlot(object: obj, entries: polyEntries, deoptID: deoptID),
                            type: .tagged,
                            word: w
                        )
                    } else {
                        env[dst] = emitVal(
                            .runtimeFallback(bytecodeWord: w, operands: [obj], deoptID: deoptID),
                            type: .tagged,
                            word: w
                        )
                    }

                case .getSuperBase:
                    let dst = regOf(ops[0].word)
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let fnVal = readReg(JSBytecode.functionRegister)
                    env[dst] = emitVal(
                        .loadSuperBase(function: fnVal, deoptID: deoptID),
                        type: .object,
                        word: w
                    )

                case .getSuperNamed:
                    let dst = regOf(ops[0].word)
                    let base = readReg(regOf(ops[1].word))
                    let recv = readReg(regOf(ops[3].word))
                    let cacheIdx = Int(ops[4].word) / MemoryLayout<JSReadCache>.stride
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    if let entry = feedback?.monomorphicReadEntry(at: cacheIdx) {
                        switch entry.kind {
                        case .absent:
                            _ = emit(.guardProtoChain(base, entry: entry, deoptID: deoptID), word: w)
                            env[dst] = emitVal(.constUndefined, type: .tagged, word: w)
                        case .getter:
                            if let getterCode = feedback?.monomorphicCallee(at: w) {
                                if entry.depth == 0 {
                                    _ = emit(
                                        .guardShape(
                                            base,
                                            shapeID: entry.receiverShapeID,
                                            deoptID: deoptID
                                        ),
                                        word: w
                                    )
                                } else {
                                    _ = emit(
                                        .guardProtoChain(base, entry: entry, deoptID: deoptID),
                                        word: w
                                    )
                                }
                                let getterVal =
                                    entry.depth == 0
                                    ? emitVal(
                                        .loadOwnSlot(object: base, slot: entry.slot),
                                        type: .tagged,
                                        word: w
                                    )
                                    : emitVal(
                                        .loadProtoSlot(object: base, depth: entry.depth, slot: entry.slot),
                                        type: .tagged,
                                        word: w
                                    )
                                _ = emit(
                                    .guardFunction(getterVal, expectedCode: getterCode, deoptID: deoptID),
                                    word: w
                                )
                                env[dst] = emitVal(
                                    .callDirect(
                                        callee: getterCode,
                                        calleeValue: getterVal,
                                        receiver: recv,
                                        args: [],
                                        resultReg: dst,
                                        resumeWord: insn.end,
                                        deoptID: deoptID
                                    ),
                                    type: .tagged,
                                    word: w
                                )
                            } else {
                                env[dst] = emitVal(
                                    .runtimeFallback(
                                        bytecodeWord: w,
                                        operands: [base, recv],
                                        deoptID: deoptID
                                    ),
                                    type: .tagged,
                                    word: w
                                )
                            }
                        case .data:
                            if entry.depth == 0 {
                                _ = emit(
                                    .guardShape(base, shapeID: entry.receiverShapeID, deoptID: deoptID),
                                    word: w
                                )
                                env[dst] = emitVal(
                                    .loadOwnSlot(object: base, slot: entry.slot),
                                    type: .tagged,
                                    word: w
                                )
                            } else {
                                _ = emit(.guardProtoChain(base, entry: entry, deoptID: deoptID), word: w)
                                env[dst] = emitVal(
                                    .loadProtoSlot(object: base, depth: entry.depth, slot: entry.slot),
                                    type: .tagged,
                                    word: w
                                )
                            }
                        }
                    } else {
                        env[dst] = emitVal(
                            .runtimeFallback(bytecodeWord: w, operands: [base, recv], deoptID: deoptID),
                            type: .tagged,
                            word: w
                        )
                    }

                case .getLength:
                    let dst = regOf(ops[0].word)
                    let obj = readReg(regOf(ops[1].word))
                    let cacheIdx = Int(ops[3].word) / MemoryLayout<JSReadCache>.stride
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let mask = feedback?.observedTypes(at: w) ?? []
                    if mask.isOnlyDenseArray || (mask.isEmpty && knownDenseArrayValIDs.contains(obj.id)) {
                        knownDenseArrayValIDs.insert(obj.id)
                        _ = emit(.guardDenseArray(obj, deoptID: deoptID), word: w)
                        let len = emitVal(.loadArrayLength(array: obj), type: .int32, word: w)
                        env[dst] = emitVal(.boxInt32(len), type: .tagged, word: w)
                    } else if mask.isOnlyString {
                        _ = emit(.guardString(obj, deoptID: deoptID), word: w)
                        let len = emitVal(.stringLength(string: obj), type: .int32, word: w)
                        env[dst] = emitVal(.boxInt32(len), type: .tagged, word: w)
                    } else if mask.isOnlyTypedArray,
                        let kind = feedback?.observedTypedArrayKind(at: w)
                    {
                        _ = emit(.guardTypedArray(obj, kind: kind, deoptID: deoptID), word: w)
                        let len = emitVal(.loadArrayLength(array: obj), type: .int32, word: w)
                        env[dst] = emitVal(.boxInt32(len), type: .tagged, word: w)
                    } else if let rc = feedback?.monomorphicReadCache(at: cacheIdx), rc.isOwn {
                        _ = emit(.guardShape(obj, shapeID: rc.shapeID, deoptID: deoptID), word: w)
                        env[dst] = emitVal(.loadOwnSlot(object: obj, slot: rc.slot), type: .tagged, word: w)
                    } else if let polyEntries = feedback?.polymorphicReadEntries(at: cacheIdx),
                        polyEntries.count >= 2 && polyEntries.count <= 4,
                        polyEntries.allSatisfy({ $0.kind == .data || $0.kind == .absent })
                    {
                        env[dst] = emitVal(
                            .loadPolySlot(object: obj, entries: polyEntries, deoptID: deoptID),
                            type: .tagged,
                            word: w
                        )
                    } else {
                        env[dst] = emitVal(
                            .runtimeFallback(bytecodeWord: w, operands: [obj], deoptID: deoptID),
                            type: .tagged,
                            word: w
                        )
                    }

                case .setNamed:
                    let obj = readReg(regOf(ops[0].word))
                    let val = readReg(regOf(ops[2].word))
                    let cacheIdx = Int(ops[3].word) / MemoryLayout<JSWriteCache>.stride
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    if let wc = feedback?.monomorphicWriteCache(at: cacheIdx) {
                        _ = emit(.guardShape(obj, shapeID: wc.beforeShapeID, deoptID: deoptID), word: w)
                        let newShape: UInt32? =
                            wc.beforeShapeID == wc.afterShapeID ? nil : wc.afterShapeID
                        _ = emit(
                            .storeOwnSlot(object: obj, slot: wc.slot, value: val, newShapeID: newShape),
                            word: w
                        )
                    } else if let setterCode = feedback?.monomorphicCallee(at: w),
                        let entry = feedback?.monomorphicSetterEntry(at: cacheIdx)
                    {
                        if entry.depth == 0 {
                            _ = emit(
                                .guardShape(obj, shapeID: entry.receiverShapeID, deoptID: deoptID),
                                word: w
                            )
                        } else {
                            _ = emit(.guardProtoChain(obj, entry: entry, deoptID: deoptID), word: w)
                        }
                        let setterVal =
                            entry.depth == 0
                            ? emitVal(.loadOwnSlot(object: obj, slot: entry.slot), type: .tagged, word: w)
                            : emitVal(
                                .loadProtoSlot(object: obj, depth: entry.depth, slot: entry.slot),
                                type: .tagged,
                                word: w
                            )
                        _ = emit(
                            .guardFunction(setterVal, expectedCode: setterCode, deoptID: deoptID),
                            word: w
                        )
                        _ = emitVal(
                            .callDirect(
                                callee: setterCode,
                                calleeValue: setterVal,
                                receiver: obj,
                                args: [val],
                                resultReg: -1,
                                resumeWord: insn.end,
                                deoptID: deoptID
                            ),
                            type: .tagged,
                            word: w
                        )
                    } else {
                        _ = emit(
                            .runtimeFallback(bytecodeWord: w, operands: [obj, val], deoptID: deoptID),
                            word: w
                        )
                    }

                case .getElement:
                    let dst = regOf(ops[0].word)
                    let obj = readReg(regOf(ops[1].word))
                    let key = readReg(regOf(ops[2].word))
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let mask = feedback?.observedTypes(at: w) ?? []
                    if mask.isOnlyDenseArray || (mask.isEmpty && knownDenseArrayValIDs.contains(obj.id)) {
                        knownDenseArrayValIDs.insert(obj.id)
                        _ = emit(.guardDenseArray(obj, deoptID: deoptID), word: w)
                        _ = emit(.guardInt32(key, deoptID: deoptID), word: w)
                        let idx = emitVal(.unboxInt32(key, deoptID: deoptID), type: .int32, word: w)
                        let len = emitVal(.loadArrayLength(array: obj), type: .int32, word: w)
                        _ = emit(.guardBounds(index: idx, length: len, deoptID: deoptID), word: w)
                        let storage = emitVal(.loadArrayStorage(array: obj), type: .rawPtr, word: w)
                        env[dst] = emitVal(
                            .loadDenseElem(storage: storage, index: idx, deoptID: deoptID),
                            type: .tagged,
                            word: w
                        )
                    } else if mask.isOnlyTypedArray,
                        let kind = feedback?.observedTypedArrayKind(at: w),
                        !kind.isBigInt
                    {
                        _ = emit(.guardTypedArray(obj, kind: kind, deoptID: deoptID), word: w)
                        _ = emit(.guardInt32(key, deoptID: deoptID), word: w)
                        let idx = emitVal(.unboxInt32(key, deoptID: deoptID), type: .int32, word: w)
                        let len = emitVal(.loadArrayLength(array: obj), type: .int32, word: w)
                        _ = emit(.guardBounds(index: idx, length: len, deoptID: deoptID), word: w)
                        let storage = emitVal(.loadArrayStorage(array: obj), type: .rawPtr, word: w)
                        let elemType = typedElementIRType(kind)
                        let raw = emitVal(
                            .loadTypedElem(storage: storage, index: idx, kind: kind),
                            type: elemType,
                            word: w
                        )
                        env[dst] =
                            elemType == .int32
                            ? emitVal(.boxInt32(raw), type: .tagged, word: w)
                            : emitVal(.boxFloat64(raw), type: .tagged, word: w)
                    } else if mask.isOnlyString {
                        _ = emit(.guardString(obj, deoptID: deoptID), word: w)
                        _ = emit(.guardInt32(key, deoptID: deoptID), word: w)
                        let idx = emitVal(.unboxInt32(key, deoptID: deoptID), type: .int32, word: w)
                        let len = emitVal(.stringLength(string: obj), type: .int32, word: w)
                        _ = emit(.guardBounds(index: idx, length: len, deoptID: deoptID), word: w)
                        let narrow = emitVal(.loadStringNarrowBytes(string: obj), type: .rawPtr, word: w)
                        let ch = emitVal(
                            .loadCharCodeFast(string: obj, narrowBytes: narrow, index: idx),
                            type: .int32,
                            word: w
                        )
                        env[dst] = emitVal(.charFromCode(codeUnit: ch), type: .string, word: w)
                    } else {
                        env[dst] = emitVal(
                            .runtimeFallback(bytecodeWord: w, operands: [obj, key], deoptID: deoptID),
                            type: .tagged,
                            word: w
                        )
                    }

                case .setElement:
                    let obj = readReg(regOf(ops[0].word))
                    let key = readReg(regOf(ops[1].word))
                    let val = readReg(regOf(ops[2].word))
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let mask = feedback?.observedTypes(at: w) ?? []
                    if mask.isOnlyDenseArray || (mask.isEmpty && knownDenseArrayValIDs.contains(obj.id)) {
                        knownDenseArrayValIDs.insert(obj.id)
                        _ = emit(.guardDenseArray(obj, deoptID: deoptID), word: w)
                        _ = emit(.guardInt32(key, deoptID: deoptID), word: w)
                        let idx = emitVal(.unboxInt32(key, deoptID: deoptID), type: .int32, word: w)
                        let len = emitVal(.loadArrayLength(array: obj), type: .int32, word: w)
                        _ = emit(.guardBounds(index: idx, length: len, deoptID: deoptID), word: w)
                        let storage = emitVal(.loadArrayStorage(array: obj), type: .rawPtr, word: w)
                        _ = emit(.storeDenseElem(storage: storage, index: idx, value: val), word: w)
                    } else if mask.isOnlyTypedArray,
                        let kind = feedback?.observedTypedArrayKind(at: w),
                        !kind.isBigInt
                    {
                        _ = emit(.guardTypedArray(obj, kind: kind, deoptID: deoptID), word: w)
                        _ = emit(.guardInt32(key, deoptID: deoptID), word: w)
                        let idx = emitVal(.unboxInt32(key, deoptID: deoptID), type: .int32, word: w)
                        let len = emitVal(.loadArrayLength(array: obj), type: .int32, word: w)
                        _ = emit(.guardBounds(index: idx, length: len, deoptID: deoptID), word: w)
                        let storage = emitVal(.loadArrayStorage(array: obj), type: .rawPtr, word: w)
                        let elemType = typedElementIRType(kind)
                        let rawVal: IRValue
                        if elemType == .int32 {
                            _ = emit(.guardInt32(val, deoptID: deoptID), word: w)
                            rawVal = emitVal(.unboxInt32(val, deoptID: deoptID), type: .int32, word: w)
                        } else {
                            _ = emit(.guardNumber(val, deoptID: deoptID), word: w)
                            rawVal = emitVal(.unboxFloat64(val, deoptID: deoptID), type: .float64, word: w)
                        }
                        _ = emit(
                            .storeTypedElem(storage: storage, index: idx, value: rawVal, kind: kind),
                            word: w
                        )
                    } else {
                        _ = emit(
                            .runtimeFallback(bytecodeWord: w, operands: [obj, key, val], deoptID: deoptID),
                            word: w
                        )
                    }

                // MARK: Calls
                case .call:
                    let dst = regOf(ops[0].word)
                    let win = regOf(ops[1].word)
                    let argc = Int(ops[2].word)
                    let callee = readReg(win)
                    let recv = emitVal(.constUndefined, type: .tagged, word: w)
                    let args = (0..<argc).map { readReg(win + 2 + $0) }
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    if let targetCode = feedback?.monomorphicCallee(at: w) {
                        _ = emit(.guardFunction(callee, expectedCode: targetCode, deoptID: deoptID), word: w)
                        env[dst] = emitVal(
                            .callDirect(
                                callee: targetCode,
                                calleeValue: callee,
                                receiver: recv,
                                args: args,
                                resultReg: dst,
                                resumeWord: insn.end,
                                deoptID: deoptID
                            ),
                            type: .tagged,
                            word: w
                        )
                    } else {
                        env[dst] = emitVal(
                            .callGeneric(
                                callee: callee,
                                receiver: recv,
                                args: args,
                                isMethod: false,
                                nameIndex: nil,
                                readCacheIndex: nil,
                                resultReg: dst,
                                resumeWord: insn.end,
                                deoptID: deoptID
                            ),
                            type: .tagged,
                            word: w
                        )
                    }

                case .callMethod:
                    let dst = regOf(ops[0].word)
                    let win = regOf(ops[1].word)
                    let argc = Int(ops[2].word)
                    let callee = readReg(win)
                    let recv = readReg(win + 1)
                    let args = (0..<argc).map { readReg(win + 2 + $0) }
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    if let arrInfo = knownArrayMethodValIDs[callee.id],
                        (arrInfo.isPush && argc == 1) || (!arrInfo.isPush && argc == 0)
                    {
                        _ = emit(
                            .guardNativeDirect(
                                callee,
                                expectedDirect: arrInfo.directPtr,
                                deoptID: deoptID
                            ),
                            word: w
                        )
                        if arrInfo.isPush {
                            let newLen = emitVal(
                                .arrayPush1(array: recv, value: args[0], deoptID: deoptID),
                                type: .int32,
                                word: w
                            )
                            env[dst] = emitVal(.boxInt32(newLen), type: .tagged, word: w)
                        } else {
                            env[dst] = emitVal(
                                .arrayPop(array: recv, deoptID: deoptID),
                                type: .tagged,
                                word: w
                            )
                        }
                    } else if let mathInfo = feedback?.monomorphicMathIntrinsic(at: w) {
                        _ = emit(
                            .guardNativeDirect(
                                callee,
                                expectedDirect: mathInfo.directPtr,
                                deoptID: deoptID
                            ),
                            word: w
                        )
                        switch mathInfo.intrinsic {
                        case .imul:
                            _ = emit(.guardNumber(args[0], deoptID: deoptID), word: w)
                            _ = emit(.guardNumber(args[1], deoptID: deoptID), word: w)
                            let f0 = emitVal(
                                .unboxFloat64(args[0], deoptID: deoptID),
                                type: .float64,
                                word: w
                            )
                            let f1 = emitVal(
                                .unboxFloat64(args[1], deoptID: deoptID),
                                type: .float64,
                                word: w
                            )
                            let i0 = emitVal(.f64ToI32Trunc(f0), type: .int32, word: w)
                            let i1 = emitVal(.f64ToI32Trunc(f1), type: .int32, word: w)
                            let prod = emitVal(.mathImul(i0, i1), type: .int32, word: w)
                            env[dst] = emitVal(.boxInt32(prod), type: .tagged, word: w)
                        case .clz32:
                            _ = emit(.guardNumber(args[0], deoptID: deoptID), word: w)
                            let f0 = emitVal(
                                .unboxFloat64(args[0], deoptID: deoptID),
                                type: .float64,
                                word: w
                            )
                            let i0 = emitVal(.f64ToI32Trunc(f0), type: .int32, word: w)
                            let res = emitVal(.mathClz32(i0), type: .int32, word: w)
                            env[dst] = emitVal(.boxInt32(res), type: .tagged, word: w)
                        case .min2, .max2, .hypot2:
                            _ = emit(.guardNumber(args[0], deoptID: deoptID), word: w)
                            _ = emit(.guardNumber(args[1], deoptID: deoptID), word: w)
                            let f0 = emitVal(
                                .unboxFloat64(args[0], deoptID: deoptID),
                                type: .float64,
                                word: w
                            )
                            let f1 = emitVal(
                                .unboxFloat64(args[1], deoptID: deoptID),
                                type: .float64,
                                word: w
                            )
                            let res = emitVal(
                                .mathBinaryF64(mathInfo.intrinsic, f0, f1),
                                type: .float64,
                                word: w
                            )
                            env[dst] = emitVal(.boxFloat64(res), type: .tagged, word: w)
                        case .min3, .max3:
                            let binKind: IRMathIntrinsic = mathInfo.intrinsic == .min3 ? .min2 : .max2
                            _ = emit(.guardNumber(args[0], deoptID: deoptID), word: w)
                            _ = emit(.guardNumber(args[1], deoptID: deoptID), word: w)
                            _ = emit(.guardNumber(args[2], deoptID: deoptID), word: w)
                            let f0 = emitVal(
                                .unboxFloat64(args[0], deoptID: deoptID),
                                type: .float64,
                                word: w
                            )
                            let f1 = emitVal(
                                .unboxFloat64(args[1], deoptID: deoptID),
                                type: .float64,
                                word: w
                            )
                            let f2 = emitVal(
                                .unboxFloat64(args[2], deoptID: deoptID),
                                type: .float64,
                                word: w
                            )
                            let t01 = emitVal(.mathBinaryF64(binKind, f0, f1), type: .float64, word: w)
                            let res = emitVal(.mathBinaryF64(binKind, t01, f2), type: .float64, word: w)
                            env[dst] = emitVal(.boxFloat64(res), type: .tagged, word: w)
                        case .pow2:
                            _ = emit(.guardNumber(args[0], deoptID: deoptID), word: w)
                            _ = emit(.guardNumber(args[1], deoptID: deoptID), word: w)
                            let f0 = emitVal(
                                .unboxFloat64(args[0], deoptID: deoptID),
                                type: .float64,
                                word: w
                            )
                            let f1 = emitVal(
                                .unboxFloat64(args[1], deoptID: deoptID),
                                type: .float64,
                                word: w
                            )
                            let res = emitVal(.powF64(f0, f1), type: .float64, word: w)
                            env[dst] = emitVal(.boxFloat64(res), type: .tagged, word: w)
                        default:
                            _ = emit(.guardNumber(args[0], deoptID: deoptID), word: w)
                            let f0 = emitVal(
                                .unboxFloat64(args[0], deoptID: deoptID),
                                type: .float64,
                                word: w
                            )
                            let res = emitVal(
                                .mathUnaryF64(mathInfo.intrinsic, f0),
                                type: .float64,
                                word: w
                            )
                            env[dst] = emitVal(.boxFloat64(res), type: .tagged, word: w)
                        }
                    } else if let targetCode = feedback?.monomorphicCallee(at: w) {
                        if feedback?.isForwardingCall(at: w) == true {
                            let actualRecv =
                                args.isEmpty
                                ? emitVal(.constUndefined, type: .tagged, word: w)
                                : args[0]
                            let actualArgs = args.count > 1 ? Array(args.dropFirst()) : []
                            _ = emit(
                                .guardFunction(recv, expectedCode: targetCode, deoptID: deoptID),
                                word: w
                            )
                            env[dst] = emitVal(
                                .callDirect(
                                    callee: targetCode,
                                    calleeValue: recv,
                                    receiver: actualRecv,
                                    args: actualArgs,
                                    resultReg: dst,
                                    resumeWord: insn.end,
                                    deoptID: deoptID
                                ),
                                type: .tagged,
                                word: w
                            )
                        } else {
                            _ = emit(
                                .guardFunction(callee, expectedCode: targetCode, deoptID: deoptID),
                                word: w
                            )
                            env[dst] = emitVal(
                                .callDirect(
                                    callee: targetCode,
                                    calleeValue: callee,
                                    receiver: recv,
                                    args: args,
                                    resultReg: dst,
                                    resumeWord: insn.end,
                                    deoptID: deoptID
                                ),
                                type: .tagged,
                                word: w
                            )
                        }
                    } else {
                        env[dst] = emitVal(
                            .callGeneric(
                                callee: callee,
                                receiver: recv,
                                args: args,
                                isMethod: true,
                                nameIndex: nil,
                                readCacheIndex: nil,
                                resultReg: dst,
                                resumeWord: insn.end,
                                deoptID: deoptID
                            ),
                            type: .tagged,
                            word: w
                        )
                    }

                case .callNamed:
                    let dst = regOf(ops[0].word)
                    let win = regOf(ops[1].word)
                    let argc = Int(ops[2].word)
                    let nameIdx = ops[3].word
                    let cacheIdx = Int(ops[4].word) / MemoryLayout<JSReadCache>.stride
                    let recv = readReg(win + 1)
                    let args = (0..<argc).map { readReg(win + 2 + $0) }
                    let propName = code.names[nameIdx].pointee.text.text
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let mask = feedback?.observedTypes(at: w) ?? []

                    if propName == "charCodeAt", argc == 1, mask.isOnlyString {
                        _ = emit(.guardString(recv, deoptID: deoptID), word: w)
                        _ = emit(.guardInt32(args[0], deoptID: deoptID), word: w)
                        let idx = emitVal(.unboxInt32(args[0], deoptID: deoptID), type: .int32, word: w)
                        let len = emitVal(.stringLength(string: recv), type: .int32, word: w)
                        _ = emit(.guardBounds(index: idx, length: len, deoptID: deoptID), word: w)
                        let narrow = emitVal(.loadStringNarrowBytes(string: recv), type: .rawPtr, word: w)
                        let ch = emitVal(
                            .loadCharCodeFast(string: recv, narrowBytes: narrow, index: idx),
                            type: .int32,
                            word: w
                        )
                        env[dst] = emitVal(.boxInt32(ch), type: .tagged, word: w)
                    } else if (propName == "push" && argc == 1) || (propName == "pop" && argc == 0),
                        let arrInfo = feedback?.monomorphicArrayIntrinsic(
                            at: w,
                            cacheIndex: cacheIdx,
                            propName: propName
                        ),
                        (arrInfo.isPush && argc == 1) || (!arrInfo.isPush && argc == 0),
                        let entry = feedback?.monomorphicReadEntry(at: cacheIdx)
                    {
                        if entry.depth == 0 {
                            _ = emit(
                                .guardShape(recv, shapeID: entry.receiverShapeID, deoptID: deoptID),
                                word: w
                            )
                            let fnSlot = emitVal(
                                .loadOwnSlot(object: recv, slot: entry.slot),
                                type: .tagged,
                                word: w
                            )
                            _ = emit(
                                .guardNativeDirect(
                                    fnSlot,
                                    expectedDirect: arrInfo.directPtr,
                                    deoptID: deoptID
                                ),
                                word: w
                            )
                        } else {
                            _ = emit(.guardProtoChain(recv, entry: entry, deoptID: deoptID), word: w)
                            let fnSlot = emitVal(
                                .loadProtoSlot(object: recv, depth: entry.depth, slot: entry.slot),
                                type: .tagged,
                                word: w
                            )
                            _ = emit(
                                .guardNativeDirect(
                                    fnSlot,
                                    expectedDirect: arrInfo.directPtr,
                                    deoptID: deoptID
                                ),
                                word: w
                            )
                        }
                        if arrInfo.isPush {
                            let newLen = emitVal(
                                .arrayPush1(array: recv, value: args[0], deoptID: deoptID),
                                type: .int32,
                                word: w
                            )
                            env[dst] = emitVal(.boxInt32(newLen), type: .tagged, word: w)
                        } else {
                            env[dst] = emitVal(
                                .arrayPop(array: recv, deoptID: deoptID),
                                type: .tagged,
                                word: w
                            )
                        }
                    } else if let mathInfo = feedback?.monomorphicMathIntrinsic(at: w),
                        let rc = feedback?.monomorphicReadCache(at: cacheIdx), rc.isOwn
                    {
                        _ = emit(.guardShape(recv, shapeID: rc.shapeID, deoptID: deoptID), word: w)
                        let fnSlot = emitVal(
                            .loadOwnSlot(object: recv, slot: rc.slot),
                            type: .tagged,
                            word: w
                        )
                        _ = emit(
                            .guardNativeDirect(
                                fnSlot,
                                expectedDirect: mathInfo.directPtr,
                                deoptID: deoptID
                            ),
                            word: w
                        )
                        switch mathInfo.intrinsic {
                        case .imul:
                            _ = emit(.guardNumber(args[0], deoptID: deoptID), word: w)
                            _ = emit(.guardNumber(args[1], deoptID: deoptID), word: w)
                            let f0 = emitVal(
                                .unboxFloat64(args[0], deoptID: deoptID),
                                type: .float64,
                                word: w
                            )
                            let f1 = emitVal(
                                .unboxFloat64(args[1], deoptID: deoptID),
                                type: .float64,
                                word: w
                            )
                            let i0 = emitVal(.f64ToI32Trunc(f0), type: .int32, word: w)
                            let i1 = emitVal(.f64ToI32Trunc(f1), type: .int32, word: w)
                            let prod = emitVal(.mathImul(i0, i1), type: .int32, word: w)
                            env[dst] = emitVal(.boxInt32(prod), type: .tagged, word: w)
                        case .clz32:
                            _ = emit(.guardNumber(args[0], deoptID: deoptID), word: w)
                            let f0 = emitVal(
                                .unboxFloat64(args[0], deoptID: deoptID),
                                type: .float64,
                                word: w
                            )
                            let i0 = emitVal(.f64ToI32Trunc(f0), type: .int32, word: w)
                            let res = emitVal(.mathClz32(i0), type: .int32, word: w)
                            env[dst] = emitVal(.boxInt32(res), type: .tagged, word: w)
                        case .min2, .max2, .hypot2:
                            _ = emit(.guardNumber(args[0], deoptID: deoptID), word: w)
                            _ = emit(.guardNumber(args[1], deoptID: deoptID), word: w)
                            let f0 = emitVal(
                                .unboxFloat64(args[0], deoptID: deoptID),
                                type: .float64,
                                word: w
                            )
                            let f1 = emitVal(
                                .unboxFloat64(args[1], deoptID: deoptID),
                                type: .float64,
                                word: w
                            )
                            let res = emitVal(
                                .mathBinaryF64(mathInfo.intrinsic, f0, f1),
                                type: .float64,
                                word: w
                            )
                            env[dst] = emitVal(.boxFloat64(res), type: .tagged, word: w)
                        case .min3, .max3:
                            let binKind: IRMathIntrinsic = mathInfo.intrinsic == .min3 ? .min2 : .max2
                            _ = emit(.guardNumber(args[0], deoptID: deoptID), word: w)
                            _ = emit(.guardNumber(args[1], deoptID: deoptID), word: w)
                            _ = emit(.guardNumber(args[2], deoptID: deoptID), word: w)
                            let f0 = emitVal(
                                .unboxFloat64(args[0], deoptID: deoptID),
                                type: .float64,
                                word: w
                            )
                            let f1 = emitVal(
                                .unboxFloat64(args[1], deoptID: deoptID),
                                type: .float64,
                                word: w
                            )
                            let f2 = emitVal(
                                .unboxFloat64(args[2], deoptID: deoptID),
                                type: .float64,
                                word: w
                            )
                            let t01 = emitVal(.mathBinaryF64(binKind, f0, f1), type: .float64, word: w)
                            let res = emitVal(.mathBinaryF64(binKind, t01, f2), type: .float64, word: w)
                            env[dst] = emitVal(.boxFloat64(res), type: .tagged, word: w)
                        case .pow2:
                            _ = emit(.guardNumber(args[0], deoptID: deoptID), word: w)
                            _ = emit(.guardNumber(args[1], deoptID: deoptID), word: w)
                            let f0 = emitVal(
                                .unboxFloat64(args[0], deoptID: deoptID),
                                type: .float64,
                                word: w
                            )
                            let f1 = emitVal(
                                .unboxFloat64(args[1], deoptID: deoptID),
                                type: .float64,
                                word: w
                            )
                            let res = emitVal(.powF64(f0, f1), type: .float64, word: w)
                            env[dst] = emitVal(.boxFloat64(res), type: .tagged, word: w)
                        default:
                            _ = emit(.guardNumber(args[0], deoptID: deoptID), word: w)
                            let f0 = emitVal(
                                .unboxFloat64(args[0], deoptID: deoptID),
                                type: .float64,
                                word: w
                            )
                            let res = emitVal(
                                .mathUnaryF64(mathInfo.intrinsic, f0),
                                type: .float64,
                                word: w
                            )
                            env[dst] = emitVal(.boxFloat64(res), type: .tagged, word: w)
                        }
                    } else if propName == "call", let targetCode = feedback?.monomorphicCallee(at: w) {
                        // `fn.call(actualRecv, ...actualArgs)`
                        let actualRecv =
                            args.isEmpty
                            ? emitVal(.constUndefined, type: .tagged, word: w)
                            : args[0]
                        let actualArgs = args.count > 1 ? Array(args.dropFirst()) : []
                        if let rc = feedback?.monomorphicReadCache(at: cacheIdx) {
                            _ = emit(.guardShape(recv, shapeID: rc.shapeID, deoptID: deoptID), word: w)
                        }
                        _ = emit(
                            .guardFunction(recv, expectedCode: targetCode, deoptID: deoptID),
                            word: w
                        )
                        env[dst] = emitVal(
                            .callDirect(
                                callee: targetCode,
                                calleeValue: recv,
                                receiver: actualRecv,
                                args: actualArgs,
                                resultReg: dst,
                                resumeWord: insn.end,
                                deoptID: deoptID
                            ),
                            type: .tagged,
                            word: w
                        )
                    } else if let targetCode = feedback?.monomorphicCallee(at: w),
                        let entry = feedback?.monomorphicReadEntry(at: cacheIdx),
                        entry.kind == .data
                    {
                        if entry.depth == 0 {
                            _ = emit(
                                .guardShape(recv, shapeID: entry.receiverShapeID, deoptID: deoptID),
                                word: w
                            )
                        } else {
                            _ = emit(.guardProtoChain(recv, entry: entry, deoptID: deoptID), word: w)
                        }
                        let loaded =
                            entry.depth == 0
                            ? emitVal(.loadOwnSlot(object: recv, slot: entry.slot), type: .tagged, word: w)
                            : emitVal(
                                .loadProtoSlot(object: recv, depth: entry.depth, slot: entry.slot),
                                type: .tagged,
                                word: w
                            )
                        _ = emit(
                            .guardFunction(loaded, expectedCode: targetCode, deoptID: deoptID),
                            word: w
                        )
                        env[dst] = emitVal(
                            .callDirect(
                                callee: targetCode,
                                calleeValue: loaded,
                                receiver: recv,
                                args: args,
                                resultReg: dst,
                                resumeWord: insn.end,
                                deoptID: deoptID
                            ),
                            type: .tagged,
                            word: w
                        )
                    } else if let polyEntries = feedback?.polymorphicReadEntries(at: cacheIdx),
                        polyEntries.count >= 2 && polyEntries.count <= 4,
                        let polyCallees = feedback?.polymorphicCallees(at: w),
                        polyCallees.count >= 2
                    {
                        var pairs: [(entry: IRReadCacheEntry, callee: JSBytecode)] = []
                        for entry in polyEntries where entry.kind == .data {
                            let match = polyCallees.first { mc in
                                guard mc.shapeID == entry.receiverShapeID else { return false }
                                return entry.depth == 0 || mc.protoShapeID == entry.hop0
                            }
                            if let match {
                                pairs.append((entry: entry, callee: match.callee))
                            }
                        }
                        if pairs.count >= 2 && pairs.count == polyEntries.count {
                            _ = emit(.guardObject(recv, deoptID: deoptID), word: w)
                            let mergeBID = fn.allocateBlock(bytecodeWord: insn.end)
                            var incoming: [IRPhiIncoming] = []
                            incoming.reserveCapacity(pairs.count)
                            for pairIdx in 0..<pairs.count {
                                let pair = pairs[pairIdx]
                                let isLast = pairIdx == pairs.count - 1
                                let armBID: Int
                                let nextTestBID: Int?
                                if !isLast {
                                    armBID = fn.allocateBlock(bytecodeWord: w)
                                    let nextBID = fn.allocateBlock(bytecodeWord: w)
                                    let protoShape: UInt32? = pair.entry.depth > 0 ? pair.entry.hop0 : nil
                                    let matched = emitVal(
                                        .checkShape(
                                            object: recv,
                                            shapeID: pair.entry.receiverShapeID,
                                            protoShapeID: protoShape
                                        ),
                                        type: .bool,
                                        word: w
                                    )
                                    _ = emit(
                                        .branch(
                                            condition: matched,
                                            trueTarget: armBID,
                                            falseTarget: nextBID
                                        ),
                                        word: w
                                    )
                                    nextTestBID = nextBID
                                } else {
                                    armBID = curIRBlockID
                                    nextTestBID = nil
                                }

                                switchToIRBlock(armBID)
                                if pair.entry.depth == 0 {
                                    if isLast {
                                        _ = emit(
                                            .guardShape(
                                                recv,
                                                shapeID: pair.entry.receiverShapeID,
                                                deoptID: deoptID
                                            ),
                                            word: w
                                        )
                                    }
                                } else {
                                    _ = emit(
                                        .guardProtoChain(recv, entry: pair.entry, deoptID: deoptID),
                                        word: w
                                    )
                                }
                                let loaded =
                                    pair.entry.depth == 0
                                    ? emitVal(
                                        .loadOwnSlot(object: recv, slot: pair.entry.slot),
                                        type: .tagged,
                                        word: w
                                    )
                                    : emitVal(
                                        .loadProtoSlot(
                                            object: recv,
                                            depth: pair.entry.depth,
                                            slot: pair.entry.slot
                                        ),
                                        type: .tagged,
                                        word: w
                                    )
                                _ = emit(
                                    .guardFunction(loaded, expectedCode: pair.callee, deoptID: deoptID),
                                    word: w
                                )
                                let armRes = emitVal(
                                    .callDirect(
                                        callee: pair.callee,
                                        calleeValue: loaded,
                                        receiver: recv,
                                        args: args,
                                        resultReg: dst,
                                        resumeWord: insn.end,
                                        deoptID: deoptID
                                    ),
                                    type: .tagged,
                                    word: w
                                )
                                _ = emit(.jump(target: mergeBID), word: w)
                                incoming.append(IRPhiIncoming(fromBlock: armBID, value: armRes))

                                if let nextBID = nextTestBID {
                                    switchToIRBlock(nextBID)
                                }
                            }
                            switchToIRBlock(mergeBID)
                            env[dst] = emitVal(.phi(incoming), type: .tagged, word: insn.end)
                        } else {
                            let undef = emitVal(.constUndefined, type: .tagged, word: w)
                            env[dst] = emitVal(
                                .callGeneric(
                                    callee: undef,
                                    receiver: recv,
                                    args: args,
                                    isMethod: true,
                                    nameIndex: Int(nameIdx),
                                    readCacheIndex: cacheIdx,
                                    resultReg: dst,
                                    resumeWord: insn.end,
                                    deoptID: deoptID
                                ),
                                type: .tagged,
                                word: w
                            )
                        }
                    } else {
                        let undef = emitVal(.constUndefined, type: .tagged, word: w)
                        env[dst] = emitVal(
                            .callGeneric(
                                callee: undef,
                                receiver: recv,
                                args: args,
                                isMethod: true,
                                nameIndex: Int(nameIdx),
                                readCacheIndex: cacheIdx,
                                resultReg: dst,
                                resumeWord: insn.end,
                                deoptID: deoptID
                            ),
                            type: .tagged,
                            word: w
                        )
                    }

                // MARK: Small Array Literal & Destructuring Iteration
                case .newArray:
                    let dst = regOf(ops[0].word)
                    let win = regOf(ops[1].word)
                    let count = Int(ops[2].word)
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let elems = (0..<count).map { readReg(win + $0) }
                    if count >= 1 && count <= 8 {
                        let arrV = emitVal(
                            .allocArray(elems: elems, deoptID: deoptID),
                            type: .object,
                            word: w
                        )
                        allocArrayValIDs.insert(arrV.id)
                        env[dst] = arrV
                    } else {
                        env[dst] = emitVal(
                            .runtimeFallback(bytecodeWord: w, operands: elems, deoptID: deoptID),
                            type: .object,
                            word: w
                        )
                    }

                case .getIterator:
                    let pair = regOf(ops[0].word)
                    let src = readReg(regOf(ops[1].word))
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let mask = feedback?.observedTypes(at: w) ?? []
                    if !allocArrayValIDs.contains(src.id), mask.isOnlyDenseArray {
                        _ = emit(.guardPristineArrayIter(src, deoptID: deoptID), word: w)
                        _ = emit(.guardDenseArray(src, deoptID: deoptID), word: w)
                        let zero = emitVal(.constInt32(0), type: .int32, word: w)
                        env[pair] = src
                        env[pair + 1] = emitVal(.boxRawBitsI32(zero), type: .tagged, word: w)
                    } else {
                        let iter = emitVal(.iterInit(source: src, deoptID: deoptID), type: .tagged, word: w)
                        iterInitValIDs.insert(iter.id)
                        env[pair] = iter
                        env[pair + 1] = iter
                        iterHintCount[iter.id] = 0
                    }

                case .iteratorNext:
                    let dst = regOf(ops[0].word)
                    let pair = regOf(ops[1].word)
                    let exitWord = w + Int(ops[2].word)
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let mask = feedback?.observedTypes(at: w) ?? []
                    if mask.isOnlyDenseArray,
                        let exitBC = bcBlockByWord[exitWord],
                        let fallBC = bcBlockByWord[insn.end],
                        let exitIR = irBlockIDByBC[exitBC],
                        let fallIR = irBlockIDByBC[fallBC]
                    {
                        let arr = readReg(pair)
                        let pos = readReg(pair + 1)
                        _ = emit(.guardDenseArray(arr, deoptID: deoptID), word: w)
                        let idx = emitVal(.unboxRawBitsI32(pos, deoptID: deoptID), type: .int32, word: w)
                        let len = emitVal(.loadArrayLength(array: arr), type: .int32, word: w)
                        let hasMore = emitVal(.cmpI32(.lt, idx, len), type: .bool, word: w)
                        let stepBID = fn.allocateBlock(bytecodeWord: w)
                        let doneBID = fn.allocateBlock(bytecodeWord: w)
                        _ = emit(
                            .branch(condition: hasMore, trueTarget: stepBID, falseTarget: doneBID),
                            word: w
                        )

                        // Loop-body step edge (`idx < len`)
                        switchToIRBlock(stepBID)
                        let one = emitVal(.constInt32(1), type: .int32, word: w)
                        let nextIdx = emitVal(.addI32(idx, one, deoptID: deoptID), type: .int32, word: w)
                        let stor = emitVal(.loadArrayStorage(array: arr), type: .rawPtr, word: w)
                        let elem = emitVal(
                            .loadDenseElem(storage: stor, index: idx, deoptID: deoptID),
                            type: .tagged,
                            word: w
                        )
                        let nextPos = emitVal(.boxRawBitsI32(nextIdx), type: .tagged, word: w)
                        _ = emit(.jump(target: fallIR), word: w)
                        var envStep = env
                        envStep[dst] = elem
                        envStep[pair + 1] = nextPos
                        edgePredOverride[b, default: [:]][fallBC, default: []].append(stepBID)
                        edgeOutEnv[stepBID, default: [:]][fallBC] = envStep
                        edgeOutEnvByBC[b, default: [:]][fallBC] = envStep

                        // Loop-exit edge (`idx >= len`)
                        switchToIRBlock(doneBID)
                        let undef = emitVal(.constUndefined, type: .tagged, word: w)
                        _ = emit(.jump(target: exitIR), word: w)
                        var envDone = env
                        envDone[pair] = undef
                        edgePredOverride[b, default: [:]][exitBC, default: []].append(doneBID)
                        edgeOutEnv[doneBID, default: [:]][exitBC] = envDone
                        edgeOutEnvByBC[b, default: [:]][exitBC] = envDone

                        env = envStep
                        blockTerminated = true
                    } else {
                        let usedVals = [readReg(pair), readReg(pair + 1)]
                        let res = emitVal(
                            .runtimeFallback(bytecodeWord: w, operands: usedVals, deoptID: deoptID),
                            type: .tagged,
                            word: w
                        )
                        env[dst] = res
                        let targetIR = irBlockIDByBC[bcBlockByWord[exitWord]!]!
                        let fallIR = irBlockIDByBC[bcBlockByWord[insn.end]!]!
                        let cond = emitVal(.toBool(res), type: .bool, word: w)
                        _ = emit(
                            .branch(condition: cond, trueTarget: targetIR, falseTarget: fallIR),
                            word: w
                        )
                        blockTerminated = true
                    }

                case .iteratorValue:
                    let dst = regOf(ops[0].word)
                    let pair = regOf(ops[1].word)
                    let iter = readReg(pair)
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let mask = feedback?.observedTypes(at: w) ?? []
                    if !iterInitValIDs.contains(iter.id), mask.isOnlyDenseArray {
                        let pos = readReg(pair + 1)
                        _ = emit(.guardDenseArray(iter, deoptID: deoptID), word: w)
                        let idx = emitVal(.unboxRawBitsI32(pos, deoptID: deoptID), type: .int32, word: w)
                        let len = emitVal(.loadArrayLength(array: iter), type: .int32, word: w)
                        _ = emit(.guardBounds(index: idx, length: len, deoptID: deoptID), word: w)
                        let stor = emitVal(.loadArrayStorage(array: iter), type: .rawPtr, word: w)
                        env[dst] = emitVal(
                            .loadDenseElem(storage: stor, index: idx, deoptID: deoptID),
                            type: .tagged,
                            word: w
                        )
                        let one = emitVal(.constInt32(1), type: .int32, word: w)
                        let nextIdx = emitVal(.addI32(idx, one, deoptID: deoptID), type: .int32, word: w)
                        env[pair + 1] = emitVal(.boxRawBitsI32(nextIdx), type: .tagged, word: w)
                    } else {
                        let hint = iterHintCount[iter.id] ?? 0
                        iterHintCount[iter.id] = hint + 1
                        env[dst] = emitVal(
                            .iterNextValue(iterator: iter, indexHint: hint, deoptID: deoptID),
                            type: .tagged,
                            word: w
                        )
                    }

                case .iteratorRest:
                    let dst = regOf(ops[0].word)
                    let pair = regOf(ops[1].word)
                    let iter = readReg(pair)
                    let startIdx = iterHintCount[iter.id] ?? 0
                    iterHintCount[iter.id] = Int.max
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    env[dst] = emitVal(
                        .iterRest(iterator: iter, startIndex: startIdx, deoptID: deoptID),
                        type: .object,
                        word: w
                    )

                case .requireObject:
                    let src = readReg(regOf(ops[0].word))
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    _ = emit(.guardObject(src, deoptID: deoptID), word: w)

                case .iteratorClose:
                    let pair = regOf(ops[0].word)
                    let iter = readReg(pair)
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    if iterInitValIDs.contains(iter.id) {
                        _ = emit(.iterClose(iterator: iter, deoptID: deoptID), word: w)
                    } else {
                        let nextOrPos = readReg(pair + 1)
                        _ = emit(
                            .iterCloseFast(iterator: iter, nextOrPos: nextOrPos, deoptID: deoptID),
                            word: w
                        )
                        env[pair] = emitVal(.constUndefined, type: .tagged, word: w)
                    }

                // MARK: Cached Environment Variable Loads & Stores
                case .getVariable, .getCallVariable:
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let varOperandIdx = insn.opcode == .getCallVariable ? 2 : 1
                    let varOffset = Int(ops[varOperandIdx].word)
                    let cachePtr = UnsafeRawPointer(code.variables.start) + varOffset
                    let envOff = JSJITOffsets.shared.environmentCache
                    let fixedStart = cachePtr.load(
                        fromByteOffset: envOff.fixedStart,
                        as: UnsafeMutableRawPointer?.self
                    )
                    let isGlobal = cachePtr.load(fromByteOffset: envOff.isGlobal, as: UInt8.self) != 0
                    let globalShape = cachePtr.load(
                        fromByteOffset: envOff.globalPlaceShape,
                        as: UInt32.self
                    )
                    let globalSlot = cachePtr.load(
                        fromByteOffset: envOff.globalPlaceSlot,
                        as: Int32.self
                    )
                    let res: IRValue
                    if fixedStart != nil {
                        res = emitVal(
                            .loadEnvVar(
                                code: code,
                                varOffset: varOffset,
                                isGlobal: false,
                                globalSlot: -1,
                                scopeOwner: nil,
                                deoptID: deoptID
                            ),
                            type: .tagged,
                            word: w
                        )
                    } else if isGlobal && globalShape != 0 {
                        res = emitVal(
                            .loadEnvVar(
                                code: code,
                                varOffset: varOffset,
                                isGlobal: true,
                                globalSlot: globalSlot,
                                scopeOwner: nil,
                                deoptID: deoptID
                            ),
                            type: .tagged,
                            word: w
                        )
                    } else {
                        res = emitVal(
                            .runtimeFallback(bytecodeWord: w, operands: [], deoptID: deoptID),
                            type: .tagged,
                            word: w
                        )
                    }
                    if insn.opcode == .getCallVariable {
                        env[regOf(ops[0].word)] = res
                        env[regOf(ops[1].word)] = emitVal(.constUndefined, type: .tagged, word: w)
                    } else {
                        env[regOf(ops[0].word)] = res
                    }

                case .setVariable:
                    let varOffset = Int(ops[0].word)
                    let val = readReg(regOf(ops[1].word))
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let cachePtr = UnsafeRawPointer(code.variables.start) + varOffset
                    let envOff = JSJITOffsets.shared.environmentCache
                    let fixedStart = cachePtr.load(
                        fromByteOffset: envOff.fixedStart,
                        as: UnsafeMutableRawPointer?.self
                    )
                    let isGlobal = cachePtr.load(fromByteOffset: envOff.isGlobal, as: UInt8.self) != 0
                    let globalWriteShape = cachePtr.load(
                        fromByteOffset: envOff.globalWritePlaceShape,
                        as: UInt32.self
                    )
                    let globalWriteSlot = cachePtr.load(
                        fromByteOffset: envOff.globalWritePlaceSlot,
                        as: Int32.self
                    )
                    if fixedStart != nil {
                        _ = emit(
                            .storeEnvVar(
                                code: code,
                                varOffset: varOffset,
                                isGlobal: false,
                                globalSlot: -1,
                                value: val,
                                scopeOwner: nil,
                                deoptID: deoptID
                            ),
                            word: w
                        )
                    } else if isGlobal && globalWriteShape != 0 {
                        _ = emit(
                            .storeEnvVar(
                                code: code,
                                varOffset: varOffset,
                                isGlobal: true,
                                globalSlot: globalWriteSlot,
                                value: val,
                                scopeOwner: nil,
                                deoptID: deoptID
                            ),
                            word: w
                        )
                    } else {
                        _ = emit(
                            .runtimeFallback(bytecodeWord: w, operands: [val], deoptID: deoptID),
                            word: w
                        )
                    }

                case .resolveVariable:
                    let dst = regOf(ops[0].word)
                    let varOffset = Int(ops[1].word)
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let cachePtr = UnsafeRawPointer(code.variables.start) + varOffset
                    let envOff = JSJITOffsets.shared.environmentCache
                    let fixedStart = cachePtr.load(
                        fromByteOffset: envOff.fixedStart,
                        as: UnsafeMutableRawPointer?.self
                    )
                    let isGlobal = cachePtr.load(fromByteOffset: envOff.isGlobal, as: UInt8.self) != 0
                    let globalShape = cachePtr.load(
                        fromByteOffset: envOff.globalPlaceShape,
                        as: UInt32.self
                    )
                    let globalSlot = cachePtr.load(
                        fromByteOffset: envOff.globalPlaceSlot,
                        as: Int32.self
                    )
                    if fixedStart != nil {
                        _ = emitVal(
                            .loadEnvVar(
                                code: code,
                                varOffset: varOffset,
                                isGlobal: false,
                                globalSlot: -1,
                                scopeOwner: nil,
                                deoptID: deoptID
                            ),
                            type: .tagged,
                            word: w
                        )
                        env[dst] = emitVal(.constNull, type: .tagged, word: w)
                    } else if isGlobal && globalShape != 0 {
                        _ = emitVal(
                            .loadEnvVar(
                                code: code,
                                varOffset: varOffset,
                                isGlobal: true,
                                globalSlot: globalSlot,
                                scopeOwner: nil,
                                deoptID: deoptID
                            ),
                            type: .tagged,
                            word: w
                        )
                        let t = emitVal(.constBool(true), type: .bool, word: w)
                        env[dst] = emitVal(.boxBool(t), type: .tagged, word: w)
                    } else {
                        env[dst] = emitVal(
                            .runtimeFallback(bytecodeWord: w, operands: [], deoptID: deoptID),
                            type: .tagged,
                            word: w
                        )
                    }

                case .resolveAndGetVariable:
                    let dst = regOf(ops[0].word)
                    let refDst = regOf(ops[1].word)
                    let varOffset = Int(ops[2].word)
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let cachePtr = UnsafeRawPointer(code.variables.start) + varOffset
                    let envOff = JSJITOffsets.shared.environmentCache
                    let fixedStart = cachePtr.load(
                        fromByteOffset: envOff.fixedStart,
                        as: UnsafeMutableRawPointer?.self
                    )
                    let isGlobal = cachePtr.load(fromByteOffset: envOff.isGlobal, as: UInt8.self) != 0
                    let globalShape = cachePtr.load(
                        fromByteOffset: envOff.globalPlaceShape,
                        as: UInt32.self
                    )
                    let globalSlot = cachePtr.load(
                        fromByteOffset: envOff.globalPlaceSlot,
                        as: Int32.self
                    )
                    if fixedStart != nil {
                        env[dst] = emitVal(
                            .loadEnvVar(
                                code: code,
                                varOffset: varOffset,
                                isGlobal: false,
                                globalSlot: -1,
                                scopeOwner: nil,
                                deoptID: deoptID
                            ),
                            type: .tagged,
                            word: w
                        )
                        env[refDst] = emitVal(.constNull, type: .tagged, word: w)
                    } else if isGlobal && globalShape != 0 {
                        env[dst] = emitVal(
                            .loadEnvVar(
                                code: code,
                                varOffset: varOffset,
                                isGlobal: true,
                                globalSlot: globalSlot,
                                scopeOwner: nil,
                                deoptID: deoptID
                            ),
                            type: .tagged,
                            word: w
                        )
                        let t = emitVal(.constBool(true), type: .bool, word: w)
                        env[refDst] = emitVal(.boxBool(t), type: .tagged, word: w)
                    } else {
                        let res = emitVal(
                            .runtimeFallback(bytecodeWord: w, operands: [], deoptID: deoptID),
                            type: .tagged,
                            word: w
                        )
                        env[dst] = res
                        env[refDst] = res
                    }

                case .setResolvedVariable:
                    let varOffset = Int(ops[0].word)
                    let ref = readReg(regOf(ops[1].word))
                    let val = readReg(regOf(ops[2].word))
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let cachePtr = UnsafeRawPointer(code.variables.start) + varOffset
                    let envOff = JSJITOffsets.shared.environmentCache
                    let fixedStart = cachePtr.load(
                        fromByteOffset: envOff.fixedStart,
                        as: UnsafeMutableRawPointer?.self
                    )
                    let isGlobal = cachePtr.load(fromByteOffset: envOff.isGlobal, as: UInt8.self) != 0
                    let globalWriteShape = cachePtr.load(
                        fromByteOffset: envOff.globalWritePlaceShape,
                        as: UInt32.self
                    )
                    let globalWriteSlot = cachePtr.load(
                        fromByteOffset: envOff.globalWritePlaceSlot,
                        as: Int32.self
                    )
                    if fixedStart != nil {
                        _ = emit(
                            .storeEnvVar(
                                code: code,
                                varOffset: varOffset,
                                isGlobal: false,
                                globalSlot: -1,
                                value: val,
                                scopeOwner: nil,
                                deoptID: deoptID
                            ),
                            word: w
                        )
                    } else if isGlobal && globalWriteShape != 0 {
                        _ = emit(
                            .storeEnvVar(
                                code: code,
                                varOffset: varOffset,
                                isGlobal: true,
                                globalSlot: globalWriteSlot,
                                value: val,
                                scopeOwner: nil,
                                deoptID: deoptID
                            ),
                            word: w
                        )
                    } else {
                        _ = emit(
                            .runtimeFallback(bytecodeWord: w, operands: [ref, val], deoptID: deoptID),
                            word: w
                        )
                    }

                // MARK: Completion
                case .return:
                    let src = readReg(regOf(ops[0].word))
                    _ = emit(.returnVal(src), word: w)
                    blockTerminated = true

                case .throw:
                    let src = readReg(regOf(ops[0].word))
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    _ = emit(.throwVal(src, deoptID: deoptID), word: w)
                    blockTerminated = true

                case .throwUninitialized, .throwConstantAssignment, .throwReferenceError:
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let undef = emitVal(.constUndefined, type: .tagged, word: w)
                    _ = emit(.throwVal(undef, deoptID: deoptID), word: w)
                    blockTerminated = true

                // MARK: General Fallback for Remaining Supported Opcodes
                default:
                    let deoptID = makeSnapshot(at: w, live: live, env: env)
                    let (usedRegs, defRegs) = registerUsesAndDefs(of: insn)
                    let usedVals = usedRegs.map { readReg($0) }
                    if let targets = code.targets(of: insn), !targets.isEmpty {
                        // Branching fallback (e.g. `iteratorNext`, `forInNext`, `matchPattern`, `switchNumber`)
                        if insn.opcode == .switchNumber {
                            // Unreachable/bail via runtimeFallback + unreachable if table switch on non-int
                            _ = emit(
                                .runtimeFallback(bytecodeWord: w, operands: usedVals, deoptID: deoptID),
                                word: w
                            )
                            let targetIR = irBlockIDByBC[bcBlockByWord[targets[0]]!]!
                            _ = emit(.jump(target: targetIR), word: w)
                            blockTerminated = true
                        } else {
                            let res = emitVal(
                                .runtimeFallback(bytecodeWord: w, operands: usedVals, deoptID: deoptID),
                                type: .tagged,
                                word: w
                            )
                            for d in defRegs { env[d] = res }
                            let targetIR = irBlockIDByBC[bcBlockByWord[targets[0]]!]!
                            let fallIR = irBlockIDByBC[bcBlockByWord[insn.end]!]!
                            let cond = emitVal(.toBool(res), type: .bool, word: w)
                            _ = emit(
                                .branch(condition: cond, trueTarget: targetIR, falseTarget: fallIR),
                                word: w
                            )
                            blockTerminated = true
                        }
                    } else if defRegs.isEmpty {
                        _ = emit(
                            .runtimeFallback(bytecodeWord: w, operands: usedVals, deoptID: deoptID),
                            word: w
                        )
                    } else {
                        let res = emitVal(
                            .runtimeFallback(bytecodeWord: w, operands: usedVals, deoptID: deoptID),
                            type: .tagged,
                            word: w
                        )
                        if insn.opcode == .getCallVariable, defRegs.count == 2 {
                            env[defRegs[0]] = res
                            env[defRegs[1]] = emitVal(.constUndefined, type: .tagged, word: w)
                        } else {
                            for d in defRegs { env[d] = res }
                        }
                    }
                }
            }

            if !blockTerminated {
                let last = blockInsns.last!
                if last.end < code.wordCount, let fallBC = bcBlockByWord[last.end],
                    let fallIR = irBlockIDByBC[fallBC]
                {
                    _ = emit(.jump(target: fallIR), word: last.start)
                } else {
                    _ = emit(.unreachable, word: last.start)
                }
            }

            blockExitIRID[b] = curIRBlockID
            outEnvByBC[b] = env
        }

        // 10. Fill phi incoming edges from predecessor exit environments
        for b in rpo {
            guard let phiRegs = phiRegsByBlock[b] else { continue }
            let irBID = irBlockIDByBC[b]!
            let irBIdx = fn.blockIndex(for: irBID)!
            let predBCs = bcPreds[b]
            for (phiIdx, reg) in phiRegs.enumerated() {
                var incoming: [IRPhiIncoming] = []
                incoming.reserveCapacity(predBCs.count)
                for pBC in predBCs {
                    if let overrides = edgePredOverride[pBC]?[b] {
                        var seen = Set<Int>()
                        for pIR in overrides where seen.insert(pIR).inserted {
                            let val = edgeOutEnv[pIR]?[b]?[reg] ?? outEnvByBC[pBC]?[reg] ?? initialUndef
                            incoming.append(IRPhiIncoming(fromBlock: pIR, value: val))
                        }
                    } else {
                        let pIR = blockExitIRID[pBC] ?? irBlockIDByBC[pBC]!
                        let val = edgeOutEnvByBC[pBC]?[b]?[reg] ?? outEnvByBC[pBC]?[reg] ?? initialUndef
                        incoming.append(IRPhiIncoming(fromBlock: pIR, value: val))
                    }
                }
                fn.blocks[irBIdx].instructions[phiIdx].op = .phi(incoming)
            }
        }

        // 11. Recompute CFG/dominators/loops and remove trivial phis
        fn.recomputeCFGAndLoops()
        eliminateTrivialPhis(&fn)

        return .success(fn)
    }

    // MARK: - Builder Helpers

    private enum BinaryArithKind {
        case add, sub, mul, div, rem, pow
    }

    private static func unreachableCase() -> Never {
        fatalError("unreachable arithmetic kind")
    }

    private static func exactInt32(_ d: Double) -> Int32? {
        if d.isZero && d.sign == .minus { return nil }
        return Int32(exactly: d)
    }

    private static func typedElementIRType(_ kind: JSTypedElementKind) -> IRType {
        switch kind {
        case .int8, .uint8, .uint8Clamped, .int16, .uint16, .int32:
            return .int32
        case .uint32, .float16, .float32, .float64, .bigInt64, .bigUint64:
            return .float64
        }
    }

    static func isUnsupportedOpcode(_ opcode: JSOpcode) -> Bool {
        switch opcode {
        case .pushWith,
            .createGenerator, .yield, .yieldStar, .returnGenerator,
            .await, .returnAsync, .yieldAsync, .delegate, .returnAsyncGenerator,
            .getAsyncIterator, .asyncNext, .iteratorResult, .asyncClose, .checkClosed,
            .getDisposer, .dispose, .getAsyncDisposer, .disposeNext, .disposalFailed:
            return true
        default:
            return false
        }
    }

    private static func isControlFlowOpcode(_ opcode: JSOpcode) -> Bool {
        if !opcode.format.continues { return true }
        return opcode.format.operands.contains { $0 == .jump || $0 == .backJump || $0 == .table }
    }

    private static func makeBitI32Op(
        _ bitOp: IRBitwiseOp,
        _ lhs: IRValue,
        _ rhs: IRValue,
        deoptID: Int
    ) -> IROp {
        switch bitOp {
        case .and: return .bitAndI32(lhs, rhs)
        case .or: return .bitOrI32(lhs, rhs)
        case .xor: return .bitXorI32(lhs, rhs)
        case .shl: return .shlI32(lhs, rhs)
        case .shr: return .shrI32(lhs, rhs)
        case .ushr: return .ushrI32(lhs, rhs, deoptID: deoptID)
        }
    }

    private static func bitOpFor(_ opcode: JSOpcode) -> IRBitwiseOp {
        switch opcode {
        case .bitwiseAnd, .bitwiseAndNumber: return .and
        case .bitwiseOr, .bitwiseOrNumber: return .or
        case .bitwiseXor, .bitwiseXorNumber: return .xor
        case .leftShift, .leftShiftNumber: return .shl
        case .rightShift, .rightShiftNumber: return .shr
        case .unsignedRightShift, .unsignedRightShiftNumber: return .ushr
        default: fatalError("not a bitwise opcode: \(opcode)")
        }
    }

    private static func cmpOpFor(_ opcode: JSOpcode) -> IRCompareOp {
        switch opcode {
        case .less: return .lt
        case .lessOrEqual: return .le
        case .greater: return .gt
        case .greaterOrEqual: return .ge
        case .strictlyEqual: return .eq
        case .strictlyNotEqual: return .ne
        default: fatalError("not a compare opcode: \(opcode)")
        }
    }

    private static func branchCompareInfo(_ opcode: JSOpcode) -> (IRCompareOp, negated: Bool) {
        switch opcode {
        case .jumpIfLess, .jumpIfLessNumber: return (.lt, false)
        case .jumpIfNotLess, .jumpIfNotLessNumber: return (.lt, true)
        case .jumpIfGreater, .jumpIfGreaterNumber: return (.gt, false)
        case .jumpIfNotGreater, .jumpIfNotGreaterNumber: return (.gt, true)
        case .jumpIfLessOrEqual, .jumpIfLessOrEqualNumber: return (.le, false)
        case .jumpIfNotLessOrEqual, .jumpIfNotLessOrEqualNumber: return (.le, true)
        case .jumpIfGreaterOrEqual, .jumpIfGreaterOrEqualNumber: return (.ge, false)
        case .jumpIfNotGreaterOrEqual, .jumpIfNotGreaterOrEqualNumber: return (.ge, true)
        case .jumpIfStrictlyEqual, .jumpIfStrictlyEqualNumber: return (.eq, false)
        case .jumpIfStrictlyNotEqual, .jumpIfStrictlyNotEqualNumber: return (.ne, false)
        default: fatalError("not a branch compare opcode: \(opcode)")
        }
    }

    /// Returns `(uses, defs)` bytecode register indices for `insn`.
    private static func registerUsesAndDefs(of insn: JSInstruction) -> (uses: [Int], defs: [Int]) {
        var uses: [Int] = []
        var defs: [Int] = []
        let ops = insn.operands

        func reg(_ word: Int32) -> Int { JSBytecode.value(ofOperand: word)! }

        for (i, operand) in ops.enumerated() {
            switch operand.kind {
            case .source:
                uses.append(reg(operand.word))
            case .destination:
                defs.append(reg(operand.word))
            case .update:
                let r = reg(operand.word)
                uses.append(r)
                defs.append(r)
            case .pair:
                let r = reg(operand.word)
                if insn.opcode == .getIterator || insn.opcode == .getAsyncIterator {
                    defs.append(r)
                    defs.append(r + 1)
                } else if insn.opcode == .iteratorClose || insn.opcode == .endFinally {
                    uses.append(r)
                    uses.append(r + 1)
                } else {
                    uses.append(r)
                    uses.append(r + 1)
                    defs.append(r)
                    defs.append(r + 1)
                }
            case .window:
                let base = reg(operand.word)
                let countWord = Int(ops[i + 1].word)
                if ops[i + 1].kind == .arguments {
                    switch insn.opcode {
                    case .call:
                        uses.append(base)
                        for k in 0..<countWord { uses.append(base + 2 + k) }
                    case .callNamed:
                        uses.append(base + 1)
                        for k in 0..<countWord { uses.append(base + 2 + k) }
                    default:
                        for k in 0..<(2 + countWord) { uses.append(base + k) }
                    }
                } else {
                    for k in 0..<countWord { uses.append(base + k) }
                }
            default:
                break
            }
        }
        return (uses, defs)
    }

    /// Removes trivial `phi` nodes whose non-self incoming operands all refer to the same SSA value.
    static func eliminateTrivialPhis(_ fn: inout IRFunction) {
        var changed = true
        while changed {
            changed = false
            var replacements: [Int: IRValue] = [:]
            for bIdx in fn.blocks.indices {
                var kept: [IRInstruction]? = nil
                let insns = fn.blocks[bIdx].instructions
                for idx in insns.indices {
                    let inst = insns[idx]
                    guard case .phi(let incoming) = inst.op, let res = inst.result else {
                        if kept != nil {
                            kept!.append(contentsOf: insns[idx...])
                        }
                        break
                    }
                    var unique: IRValue?
                    var isTrivial = true
                    for edge in incoming {
                        var v = edge.value
                        while let next = replacements[v.id] { v = next }
                        if v.id == res.id { continue }
                        if let u = unique {
                            if u.id != v.id {
                                isTrivial = false
                                break
                            }
                        } else {
                            unique = v
                        }
                    }
                    if isTrivial, let replacement = unique {
                        if kept == nil {
                            kept = Array(insns[0..<idx])
                        }
                        replacements[res.id] = replacement
                        changed = true
                    } else if kept != nil {
                        kept!.append(inst)
                    }
                }
                if let kept {
                    fn.blocks[bIdx].instructions = kept
                }
            }
            if !replacements.isEmpty {
                fn.replaceAllUses(mapping: replacements)
            }
        }
    }
}

// MARK: - IR Verifier

/// Errors detected by `IRVerifier.verify(_:)`.
enum IRVerificationError: Error, Equatable, Sendable, CustomStringConvertible {
    case emptyFunction
    case entryBlockHasPredecessors(blockID: Int)
    case duplicateBlockID(Int)
    case unreachableBlock(Int)
    case missingTerminator(blockID: Int)
    case midBlockTerminator(blockID: Int, index: Int)
    case phiAfterNonPhi(blockID: Int, index: Int)
    case invalidTargetBlock(fromBlock: Int, targetBlock: Int)
    case cfgEdgeMismatch(String)
    case duplicateSSADefinition(valueID: Int)
    case invalidValueID(Int)
    case valueTypeMismatch(valueID: Int, expected: IRType, actual: IRType)
    case undefinedValueUse(valueID: Int, blockID: Int)
    case useNotDominatedByDef(valueID: Int, defBlock: Int, useBlock: Int)
    case phiArityMismatch(blockID: Int, expected: Int, actual: Int)
    case phiPredecessorMismatch(blockID: Int, expected: [Int], actual: [Int])
    case typeError(blockID: Int, index: Int, message: String)
    case invalidDeoptID(blockID: Int, index: Int, deoptID: Int)
    case invalidDeoptSnapshot(deoptID: Int, message: String)

    var description: String {
        switch self {
        case .emptyFunction: return "IRFunction has no blocks"
        case .entryBlockHasPredecessors(let id): return "entry block bb\(id) has predecessors"
        case .duplicateBlockID(let id): return "duplicate block id bb\(id)"
        case .unreachableBlock(let id): return "unreachable block bb\(id)"
        case .missingTerminator(let id): return "block bb\(id) has no terminator"
        case .midBlockTerminator(let id, let i): return "terminator at bb\(id)[\(i)] before block end"
        case .phiAfterNonPhi(let id, let i): return "phi at bb\(id)[\(i)] after non-phi instruction"
        case .invalidTargetBlock(let f, let t): return "bb\(f) branches to nonexistent bb\(t)"
        case .cfgEdgeMismatch(let m): return "CFG edge mismatch: \(m)"
        case .duplicateSSADefinition(let v): return "duplicate SSA definition of v\(v)"
        case .invalidValueID(let v): return "out-of-range value id v\(v)"
        case .valueTypeMismatch(let v, let e, let a):
            return "value v\(v) type mismatch: table=\(e), operand=\(a)"
        case .undefinedValueUse(let v, let b): return "use of undefined v\(v) in bb\(b)"
        case .useNotDominatedByDef(let v, let db, let ub):
            return "use of v\(v) in bb\(ub) is not dominated by def in bb\(db)"
        case .phiArityMismatch(let b, let e, let a):
            return "phi in bb\(b) has \(a) incoming edges, expected \(e)"
        case .phiPredecessorMismatch(let b, let e, let a):
            return "phi in bb\(b) incoming blocks \(a) do not match predecessors \(e)"
        case .typeError(let b, let i, let m): return "type error at bb\(b)[\(i)]: \(m)"
        case .invalidDeoptID(let b, let i, let d): return "invalid deoptID #\(d) at bb\(b)[\(i)]"
        case .invalidDeoptSnapshot(let d, let m): return "invalid deopt snapshot #\(d): \(m)"
        }
    }
}

/// Validates SSA uniqueness, dominance of uses over defs, phi edge arity, type rules,
/// CFG terminator validity, and deopt snapshot chains.
enum IRVerifier {
    static func verify(_ fn: IRFunction) throws {
        guard !fn.blocks.isEmpty else { throw IRVerificationError.emptyFunction }

        var idxByID: [Int: Int] = [:]
        for (idx, block) in fn.blocks.enumerated() {
            guard idxByID[block.id] == nil else {
                throw IRVerificationError.duplicateBlockID(block.id)
            }
            idxByID[block.id] = idx
        }

        let entryID = fn.blocks[0].id
        if !fn.blocks[0].predecessors.isEmpty {
            throw IRVerificationError.entryBlockHasPredecessors(blockID: entryID)
        }

        // 1. Validate terminators, phi placement, and CFG edges
        var expectedPreds: [Int: [Int]] = Dictionary(uniqueKeysWithValues: fn.blocks.map { ($0.id, []) })
        for block in fn.blocks {
            guard let last = block.instructions.last, last.op.isTerminator else {
                throw IRVerificationError.missingTerminator(blockID: block.id)
            }
            var seenNonPhi = false
            for (idx, inst) in block.instructions.enumerated() {
                if inst.op.isPhi {
                    if seenNonPhi {
                        throw IRVerificationError.phiAfterNonPhi(blockID: block.id, index: idx)
                    }
                } else {
                    seenNonPhi = true
                }
                if inst.op.isTerminator, idx != block.instructions.count - 1 {
                    throw IRVerificationError.midBlockTerminator(blockID: block.id, index: idx)
                }
            }
            let targets = last.op.successorTargets
            for t in targets {
                guard idxByID[t] != nil else {
                    throw IRVerificationError.invalidTargetBlock(fromBlock: block.id, targetBlock: t)
                }
                expectedPreds[t]!.append(block.id)
            }
            if block.successors != targets {
                throw IRVerificationError.cfgEdgeMismatch(
                    "bb\(block.id).successors=\(block.successors) != terminator targets=\(targets)"
                )
            }
        }
        for block in fn.blocks {
            if block.predecessors.sorted() != expectedPreds[block.id]!.sorted() {
                throw IRVerificationError.cfgEdgeMismatch(
                    "bb\(block.id).predecessors=\(block.predecessors) != expected=\(expectedPreds[block.id]!)"
                )
            }
        }

        // 2. Independently check reachability and compute dominators
        var visited = Set<Int>()
        var postOrder: [Int] = []
        func dfs(_ id: Int) {
            guard visited.insert(id).inserted, let idx = idxByID[id] else { return }
            for s in fn.blocks[idx].successors { dfs(s) }
            postOrder.append(id)
        }
        dfs(entryID)
        for block in fn.blocks where !visited.contains(block.id) {
            throw IRVerificationError.unreachableBlock(block.id)
        }
        let rpo = Array(postOrder.reversed())
        let rpoPos = Dictionary(uniqueKeysWithValues: rpo.enumerated().map { ($1, $0) })

        var idom: [Int: Int] = [entryID: entryID]
        func intersect(_ b1: Int, _ b2: Int) -> Int {
            var f1 = b1
            var f2 = b2
            while f1 != f2 {
                while rpoPos[f1]! > rpoPos[f2]! { f1 = idom[f1]! }
                while rpoPos[f2]! > rpoPos[f1]! { f2 = idom[f2]! }
            }
            return f1
        }
        var changed = true
        while changed {
            changed = false
            for b in rpo where b != entryID {
                var newIDom: Int?
                for p in expectedPreds[b]! where idom[p] != nil {
                    newIDom = newIDom.map { intersect(p, $0) } ?? p
                }
                if let newIDom, idom[b] != newIDom {
                    idom[b] = newIDom
                    changed = true
                }
            }
        }

        func dominates(_ dom: Int, _ node: Int) -> Bool {
            var cur = node
            while true {
                if cur == dom { return true }
                let next = idom[cur]!
                if next == cur { return false }
                cur = next
            }
        }

        // 3. Check SSA def uniqueness and record definition sites
        var defSite: [Int: (blockID: Int, index: Int)] = [:]
        for block in fn.blocks {
            for (idx, inst) in block.instructions.enumerated() {
                if let res = inst.result {
                    guard res.id >= 0 && res.id < fn.values.count else {
                        throw IRVerificationError.invalidValueID(res.id)
                    }
                    let tableType = fn.values[res.id].type
                    if res.type != tableType {
                        throw IRVerificationError.valueTypeMismatch(
                            valueID: res.id,
                            expected: tableType,
                            actual: res.type
                        )
                    }
                    guard defSite[res.id] == nil else {
                        throw IRVerificationError.duplicateSSADefinition(valueID: res.id)
                    }
                    defSite[res.id] = (blockID: block.id, index: idx)
                }
            }
        }

        func checkValue(_ v: IRValue, atBlock useBlock: Int, index useIndex: Int, isPhi: Bool = false) throws
        {
            guard v.id >= 0 && v.id < fn.values.count else {
                throw IRVerificationError.invalidValueID(v.id)
            }
            let tableType = fn.values[v.id].type
            if v.type != tableType {
                throw IRVerificationError.valueTypeMismatch(
                    valueID: v.id,
                    expected: tableType,
                    actual: v.type
                )
            }
            guard let def = defSite[v.id] else {
                throw IRVerificationError.undefinedValueUse(valueID: v.id, blockID: useBlock)
            }
            if isPhi {
                if !dominates(def.blockID, useBlock) {
                    throw IRVerificationError.useNotDominatedByDef(
                        valueID: v.id,
                        defBlock: def.blockID,
                        useBlock: useBlock
                    )
                }
            } else {
                if def.blockID == useBlock {
                    if def.index >= useIndex {
                        throw IRVerificationError.useNotDominatedByDef(
                            valueID: v.id,
                            defBlock: def.blockID,
                            useBlock: useBlock
                        )
                    }
                } else if !dominates(def.blockID, useBlock) {
                    throw IRVerificationError.useNotDominatedByDef(
                        valueID: v.id,
                        defBlock: def.blockID,
                        useBlock: useBlock
                    )
                }
            }
        }

        // 4. Verify every instruction: uses, dominance, phi arity, types, and deoptIDs
        for block in fn.blocks {
            for (idx, inst) in block.instructions.enumerated() {
                if case .phi(let incoming) = inst.op {
                    if incoming.count != block.predecessors.count {
                        throw IRVerificationError.phiArityMismatch(
                            blockID: block.id,
                            expected: block.predecessors.count,
                            actual: incoming.count
                        )
                    }
                    let inBlocks = incoming.map(\.fromBlock).sorted()
                    let predBlocks = block.predecessors.sorted()
                    if inBlocks != predBlocks {
                        throw IRVerificationError.phiPredecessorMismatch(
                            blockID: block.id,
                            expected: predBlocks,
                            actual: inBlocks
                        )
                    }
                    for edge in incoming {
                        try checkValue(edge.value, atBlock: edge.fromBlock, index: Int.max, isPhi: true)
                    }
                } else {
                    for operand in inst.op.operands {
                        try checkValue(operand, atBlock: block.id, index: idx)
                    }
                }

                try verifyTypes(inst, blockID: block.id, index: idx)

                if let deoptID = inst.op.deoptID {
                    guard deoptID >= 0 && deoptID < fn.deoptSnapshots.count else {
                        throw IRVerificationError.invalidDeoptID(
                            blockID: block.id,
                            index: idx,
                            deoptID: deoptID
                        )
                    }
                    try verifySnapshotChain(
                        deoptID,
                        in: fn,
                        useBlock: block.id,
                        useIndex: idx,
                        checkValue: { v in try checkValue(v, atBlock: block.id, index: idx) }
                    )
                }
            }
        }
    }

    private static func verifySnapshotChain(
        _ startID: Int,
        in fn: IRFunction,
        useBlock: Int,
        useIndex: Int,
        checkValue: (IRValue) throws -> Void
    ) throws {
        var seen = Set<Int>()
        var cur: Int? = startID
        while let snapID = cur {
            guard snapID >= 0 && snapID < fn.deoptSnapshots.count else {
                throw IRVerificationError.invalidDeoptSnapshot(
                    deoptID: startID,
                    message: "dangling callerSnapshotID #\(snapID)"
                )
            }
            guard seen.insert(snapID).inserted else {
                throw IRVerificationError.invalidDeoptSnapshot(
                    deoptID: snapID,
                    message: "cycle in callerSnapshotID chain"
                )
            }
            let snap = fn.deoptSnapshots[snapID]
            if snap.id != snapID {
                throw IRVerificationError.invalidDeoptSnapshot(
                    deoptID: snapID,
                    message: "snapshot.id (\(snap.id)) != index (\(snapID))"
                )
            }
            if snap.resumeWord < 0 || snap.resumeWord >= snap.calleeCode.wordCount {
                throw IRVerificationError.invalidDeoptSnapshot(
                    deoptID: snapID,
                    message:
                        "resumeWord \(snap.resumeWord) out of bounds (wordCount=\(snap.calleeCode.wordCount))"
                )
            }
            for (reg, val) in snap.liveRegisters {
                if val.type == .rawPtr {
                    throw IRVerificationError.invalidDeoptSnapshot(
                        deoptID: snapID,
                        message: "rawPtr \(val) leaked into live register r\(reg)"
                    )
                }
                try checkValue(val)
            }
            cur = snap.callerSnapshotID
        }
    }

    private static func verifyTypes(_ inst: IRInstruction, blockID: Int, index: Int) throws {
        func fail(_ msg: String) throws -> Never {
            throw IRVerificationError.typeError(blockID: blockID, index: index, message: msg)
        }
        func expectResult(_ expected: IRType) throws {
            guard let res = inst.result else { try fail("expected result of type \(expected)") }
            if res.type != expected {
                try fail("expected result \(expected), got \(res.type)")
            }
        }
        func expectVoid() throws {
            if let res = inst.result {
                try fail("expected void op, got result \(res)")
            }
        }
        func expectTagged(_ v: IRValue, _ name: String) throws {
            if !v.type.isTaggedCompatible {
                try fail("\(name) must be tagged-compatible, got \(v.type)")
            }
        }
        func expectType(_ v: IRValue, _ expected: IRType, _ name: String) throws {
            if v.type != expected {
                try fail("\(name) must be \(expected), got \(v.type)")
            }
        }

        switch inst.op {
        case .constInt32: try expectResult(.int32)
        case .constFloat64: try expectResult(.float64)
        case .constBool: try expectResult(.bool)
        case .constString: try expectResult(.string)
        case .constNull, .constUndefined, .constTagged, .param: try expectResult(.tagged)
        case .phi(let incoming):
            guard let res = inst.result else { try fail("phi must have a result") }
            if res.type == .rawPtr { try fail("phi cannot have rawPtr type") }
            for edge in incoming {
                if res.type == .tagged {
                    try expectTagged(edge.value, "phi incoming")
                } else {
                    try expectType(edge.value, res.type, "phi incoming")
                }
            }
        case .guardInt32(let v, _):
            try expectVoid()
            if !v.type.isTaggedCompatible && v.type != .int32 && v.type != .float64 {
                try fail("guardInt32 operand must be tagged, i32, or f64, got \(v.type)")
            }
        case .guardNumber(let v, _):
            try expectVoid()
            if !v.type.isTaggedCompatible && v.type != .int32 && v.type != .float64 {
                try fail("guardNumber operand must be tagged/i32/f64, got \(v.type)")
            }
        case .guardBool(let v, _):
            try expectVoid()
            if !v.type.isTaggedCompatible && v.type != .bool {
                try fail("guardBool operand must be tagged or bool, got \(v.type)")
            }
        case .guardObject(let v, _), .guardShape(let v, _, _), .guardProtoChain(let v, _, _),
            .guardFunction(let v, _, _), .guardNativeDirect(let v, _, _),
            .guardDenseArray(let v, _), .guardTypedArray(let v, _, _):
            try expectVoid()
            try expectTagged(v, "object guard operand")
        case .guardString(let v, _):
            try expectVoid()
            try expectTagged(v, "string guard operand")
        case .guardBounds(let idx, let len, _):
            try expectVoid()
            try expectType(idx, .int32, "guardBounds index")
            try expectType(len, .int32, "guardBounds length")
        case .guardArrayIteratorIntact:
            try expectVoid()
        case .guardPristineArrayIter(let arr, _):
            try expectVoid()
            try expectTagged(arr, "guardPristineArrayIter array")
        case .addI32(let a, let b, _), .subI32(let a, let b, _), .mulI32(let a, let b, _),
            .addI32Wrap(let a, let b), .subI32Wrap(let a, let b), .mulI32Wrap(let a, let b),
            .remI32(let a, let b, _),
            .bitAndI32(let a, let b), .bitOrI32(let a, let b), .bitXorI32(let a, let b),
            .shlI32(let a, let b), .shrI32(let a, let b), .ushrI32(let a, let b, _),
            .ushrI32Raw(let a, let b):
            try expectType(a, .int32, "lhs")
            try expectType(b, .int32, "rhs")
            try expectResult(.int32)
        case .negI32(let a, _), .bitNotI32(let a):
            try expectType(a, .int32, "operand")
            try expectResult(.int32)
        case .cmpI32(_, let a, let b):
            try expectType(a, .int32, "lhs")
            try expectType(b, .int32, "rhs")
            try expectResult(.bool)
        case .addF64(let a, let b), .subF64(let a, let b), .mulF64(let a, let b),
            .divF64(let a, let b), .remF64(let a, let b), .powF64(let a, let b):
            try expectType(a, .float64, "lhs")
            try expectType(b, .float64, "rhs")
            try expectResult(.float64)
        case .negF64(let a), .mathUnaryF64(_, let a):
            try expectType(a, .float64, "operand")
            try expectResult(.float64)
        case .mathBinaryF64(_, let a, let b):
            try expectType(a, .float64, "lhs")
            try expectType(b, .float64, "rhs")
            try expectResult(.float64)
        case .mathClz32(let a):
            try expectType(a, .int32, "operand")
            try expectResult(.int32)
        case .mathImul(let a, let b):
            try expectType(a, .int32, "lhs")
            try expectType(b, .int32, "rhs")
            try expectResult(.int32)
        case .cmpF64(_, let a, let b):
            try expectType(a, .float64, "lhs")
            try expectType(b, .float64, "rhs")
            try expectResult(.bool)
        case .genericAdd(let a, let b, _), .genericSub(let a, let b, _), .genericMul(let a, let b, _),
            .genericDiv(let a, let b, _), .genericRem(let a, let b, _), .genericPow(let a, let b, _),
            .genericBitOp(_, let a, let b, _):
            try expectTagged(a, "lhs")
            try expectTagged(b, "rhs")
            try expectResult(.tagged)
        case .genericNeg(let a, _), .genericBitNot(let a, _), .toNumber(let a, _):
            try expectTagged(a, "operand")
            try expectResult(.tagged)
        case .genericCmp(_, let a, let b, _), .strictEq(let a, let b), .strictNe(let a, let b):
            try expectTagged(a, "lhs")
            try expectTagged(b, "rhs")
            try expectResult(.bool)
        case .isNullish(let a), .isUndefined(let a), .toBool(let a):
            try expectTagged(a, "operand")
            try expectResult(.bool)
        case .logicalNot(let a):
            try expectType(a, .bool, "operand")
            try expectResult(.bool)
        case .boxInt32(let a):
            try expectType(a, .int32, "boxInt32 operand")
            try expectResult(.tagged)
        case .boxFloat64(let a):
            try expectType(a, .float64, "boxFloat64 operand")
            try expectResult(.tagged)
        case .boxBool(let a):
            try expectType(a, .bool, "boxBool operand")
            try expectResult(.tagged)
        case .boxRawBitsI32(let a):
            try expectType(a, .int32, "boxRawBitsI32 operand")
            try expectResult(.tagged)
        case .unboxInt32(let a, _):
            try expectTagged(a, "unboxInt32 operand")
            try expectResult(.int32)
        case .unboxFloat64(let a, _):
            try expectTagged(a, "unboxFloat64 operand")
            try expectResult(.float64)
        case .unboxBool(let a, _):
            try expectTagged(a, "unboxBool operand")
            try expectResult(.bool)
        case .unboxRawBitsI32(let a, _):
            try expectTagged(a, "unboxRawBitsI32 operand")
            try expectResult(.int32)
        case .i32ToF64(let a):
            try expectType(a, .int32, "i32ToF64 operand")
            try expectResult(.float64)
        case .f64ToI32(let a, _), .f64ToI32Trunc(let a):
            try expectType(a, .float64, "f64ToI32 operand")
            try expectResult(.int32)
        case .loadOwnSlot(let obj, _), .loadProtoSlot(let obj, _, _):
            try expectTagged(obj, "loadSlot object")
            try expectResult(.tagged)
        case .loadPolySlot(let obj, let entries, _):
            try expectTagged(obj, "loadPolySlot object")
            if entries.isEmpty {
                throw IRVerificationError.typeError(
                    blockID: blockID,
                    index: index,
                    message: "loadPolySlot requires at least one entry"
                )
            }
            try expectResult(.tagged)
        case .checkShape(let obj, _, _):
            try expectTagged(obj, "checkShape object")
            try expectResult(.bool)
        case .loadSuperBase(let fnVal, _):
            try expectTagged(fnVal, "loadSuperBase function")
            try expectResult(.object)
        case .storeOwnSlot(let obj, _, let val, _):
            try expectVoid()
            try expectTagged(obj, "storeOwnSlot object")
            try expectTagged(val, "storeOwnSlot value")
        case .loadDenseElem(let storage, let idx, _):
            try expectType(storage, .rawPtr, "loadDenseElem storage")
            try expectType(idx, .int32, "loadDenseElem index")
            try expectResult(.tagged)
        case .storeDenseElem(let storage, let idx, let val):
            try expectVoid()
            try expectType(storage, .rawPtr, "storeDenseElem storage")
            try expectType(idx, .int32, "storeDenseElem index")
            try expectTagged(val, "storeDenseElem value")
        case .arrayPush1(let array, let val, _):
            try expectTagged(array, "arrayPush1 array")
            try expectTagged(val, "arrayPush1 value")
            try expectResult(.int32)
        case .arrayPop(let array, _):
            try expectTagged(array, "arrayPop array")
            try expectResult(.tagged)
        case .loadTypedElem(let storage, let idx, let kind):
            try expectType(storage, .rawPtr, "loadTypedElem storage")
            try expectType(idx, .int32, "loadTypedElem index")
            let expected: IRType =
                switch kind {
                case .int8, .uint8, .uint8Clamped, .int16, .uint16, .int32: .int32
                default: .float64
                }
            try expectResult(expected)
        case .storeTypedElem(let storage, let idx, let val, let kind):
            try expectVoid()
            try expectType(storage, .rawPtr, "storeTypedElem storage")
            try expectType(idx, .int32, "storeTypedElem index")
            let expected: IRType =
                switch kind {
                case .int8, .uint8, .uint8Clamped, .int16, .uint16, .int32: .int32
                default: .float64
                }
            try expectType(val, expected, "storeTypedElem value")
        case .loadArrayLength(let arr):
            try expectTagged(arr, "loadArrayLength array")
            try expectResult(.int32)
        case .loadArrayStorage(let arr):
            try expectTagged(arr, "loadArrayStorage array")
            try expectResult(.rawPtr)
        case .loadStringNarrowBytes(let str):
            try expectTagged(str, "loadStringNarrowBytes string")
            try expectResult(.rawPtr)
        case .loadCharCodeFast(let str, let nb, let idx):
            try expectTagged(str, "loadCharCodeFast string")
            try expectType(nb, .rawPtr, "loadCharCodeFast narrowBytes")
            try expectType(idx, .int32, "loadCharCodeFast index")
            try expectResult(.int32)
        case .charFromCode(let unit):
            try expectType(unit, .int32, "charFromCode unit")
            try expectResult(.string)
        case .loadCharCode(let str, let idx):
            try expectTagged(str, "loadCharCode string")
            try expectType(idx, .int32, "loadCharCode index")
            try expectResult(.int32)
        case .stringLength(let str):
            try expectTagged(str, "stringLength string")
            try expectResult(.int32)
        case .loadEnvVar(_, _, _, _, let owner, _):
            if let owner { try expectTagged(owner, "loadEnvVar scopeOwner") }
            try expectResult(.tagged)
        case .storeEnvVar(_, _, _, _, let val, let owner, _):
            try expectVoid()
            try expectTagged(val, "storeEnvVar value")
            if let owner { try expectTagged(owner, "storeEnvVar scopeOwner") }
        case .allocArray(let elems, _):
            for (idx, elem) in elems.enumerated() {
                try expectTagged(elem, "allocArray elem\(idx)")
            }
            try expectResult(.object)
        case .iterInit(let src, _):
            try expectTagged(src, "iterInit source")
            try expectResult(.tagged)
        case .iterNextValue(let it, _, _):
            try expectTagged(it, "iterNextValue iterator")
            try expectResult(.tagged)
        case .iterRest(let it, _, _):
            try expectTagged(it, "iterRest iterator")
            try expectResult(.object)
        case .iterClose(let it, _):
            try expectVoid()
            try expectTagged(it, "iterClose iterator")
        case .iterCloseFast(let it, let nxt, _):
            try expectVoid()
            try expectTagged(it, "iterCloseFast iterator")
            try expectTagged(nxt, "iterCloseFast nextOrPos")
        case .callDirect(_, let calleeVal, let recv, let args, _, _, _):
            if let calleeVal { try expectTagged(calleeVal, "callDirect callee") }
            try expectTagged(recv, "callDirect receiver")
            for a in args { try expectTagged(a, "callDirect arg") }
            try expectResult(.tagged)
        case .callGeneric(let callee, let recv, let args, _, _, _, _, _, _):
            try expectTagged(callee, "callGeneric callee")
            try expectTagged(recv, "callGeneric receiver")
            for a in args { try expectTagged(a, "callGeneric arg") }
            try expectResult(.tagged)
        case .runtimeFallback(_, let ops, _):
            for o in ops { try expectTagged(o, "runtimeFallback operand") }
            if let res = inst.result, !res.type.isTaggedCompatible {
                try fail("runtimeFallback result must be tagged-compatible, got \(res.type)")
            }
        case .osrEntry, .stepCheck, .jump, .unreachable:
            try expectVoid()
        case .branch(let cond, _, _):
            try expectVoid()
            try expectType(cond, .bool, "branch condition")
        case .switchI32(let val, _, _, _):
            try expectVoid()
            try expectType(val, .int32, "switchI32 value")
        case .returnVal(let val):
            try expectVoid()
            try expectTagged(val, "returnVal")
        case .throwVal(let val, _):
            try expectVoid()
            try expectTagged(val, "throwVal")
        }
    }
}
