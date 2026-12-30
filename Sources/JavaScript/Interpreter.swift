import Foundation
import Platform

/// A JavaScript exception in flight.
struct JSThrow: Error, @unchecked Sendable {
    let value: JSValue
}

/// A partial property descriptor, as passed to `Object.defineProperty`.
struct JSPropertyDescriptor {
    var value: JSValue?
    var getter: JSObject?
    var hasGetter = false
    var setter: JSObject?
    var hasSetter = false
    var writable: Bool?
    var enumerable: Bool?
    var configurable: Bool?

    var isAccessor: Bool { hasGetter || hasSetter }
    var isData: Bool { value != nil || writable != nil }

    static func data(_ value: JSValue) -> JSPropertyDescriptor {
        JSPropertyDescriptor(value: value, writable: true, enumerable: true, configurable: true)
    }
}

enum JSPrimitiveHint {
    case none
    case number
    case string
}

extension Array where Element == JSValue {
    /// The argument at `index`, or `undefined` when the caller passed fewer arguments.
    func at(_ index: Int) -> JSValue { index < count ? self[index] : .undefined }
}

extension UnsafeBufferPointer where Element == JSValue {
    /// The argument at `index`, or `undefined` when the caller passed fewer arguments.
    @inline(__always)
    func at(_ index: Int) -> JSValue { index < count ? self[index] : .undefined }
}

/// The well-known symbols of a realm.
/// ECMAScript §6.1.5.1. All realms share these symbols.
struct JSWellKnownSymbols: Sendable {
    static let shared = Self()

    let iterator = JSSymbol("Symbol.iterator")
    let asyncIterator = JSSymbol("Symbol.asyncIterator")
    let dispose = JSSymbol("Symbol.dispose")
    let asyncDispose = JSSymbol("Symbol.asyncDispose")
    let hasInstance = JSSymbol("Symbol.hasInstance")
    let toPrimitive = JSSymbol("Symbol.toPrimitive")
    let toStringTag = JSSymbol("Symbol.toStringTag")
    let unscopables = JSSymbol("Symbol.unscopables")
    let isConcatSpreadable = JSSymbol("Symbol.isConcatSpreadable")
    let species = JSSymbol("Symbol.species")
    let match = JSSymbol("Symbol.match")
    let matchAll = JSSymbol("Symbol.matchAll")
    let replace = JSSymbol("Symbol.replace")
    let search = JSSymbol("Symbol.search")
    let split = JSSymbol("Symbol.split")
}

/// The realm and execution state behind a `JSContext`.
final class JSInterpreter {
    /// Swift Array and String cannot report allocation failure. Reject a single
    /// eager allocation larger than physical memory before asking Swift for it.
    static let maximumMaterializedBytes = Int(clamping: ProcessInfo.processInfo.physicalMemory)

    /// Hot scalar execution state stored outside class exclusivity tracking.
    /// `JSInterpreter` runs strictly single-threaded within a `JSContext`.
    struct ExecutionState {
        var stepsRemaining = 0
        var callDepth = 0
        /// The number of evaluated functions on the source stack. A frame stores it next to its caller. It is
        /// not next to `frame` here, because the processor stalls when it reads both at once right after
        /// one was written.
        var sourceDepth = 0
        var strict = false
        /// The script or module of the evaluated code, and the compiled function around it.
        var referrer: JSDynamicImportReferrer?
        var referrerFrame: JSFramePointer?
        var stackLimit = NativeStackLimit()
        var hasSourceStack = false
        /// Lookups that no cache answered.
        var cacheMisses = 0
        /// Where the prototypes of arrays and of array iterators have the methods that iterate arrays.
        var arrayIterator = JSRememberedSlot()
        var arrayIteratorNext = JSRememberedSlot()
        /// Where the results of iterators have `done` and `value`.
        var iteratorDone = JSRememberedSlot()
        var iteratorValue = JSRememberedSlot()
        /// The shapes of the object that the iterators of arrays inherit from and of its prototypes, as
        /// long as none of them has a `return`.
        var returnlessIterators: (receiver: UInt32, hops: JSShapeHops) = (.max, (0, 0, 0, 0, 0))
        var constructorPrototype = JSRememberedSlot()
        var generatorPrototype = JSRememberedSlot()
        var promiseConstructor = JSRememberedSlot()
        /// Where the prototype of generators has `next` and where the one behind it has the method that
        /// returns the generator itself.
        var generatorNext = JSRememberedSlot()
        var generatorIterator = JSRememberedSlot()
        /// The shapes of a generator and of the three objects that it inherits from, if it inherits both
        /// methods from the intrinsic ones.
        var plainGenerator: (receiver: UInt32, hops: JSShapeHops) = (.max, (0, 0, 0, 0, 0))
        var frameStack = JSFrameStack()
        var bindingEpoch: UInt64 = 0
        /// The innermost compiled function.
        var frame: JSFramePointer?
        /// Whether the source stack holds the frames of an error that is unwinding.
        var hasUnwinding = false
        /// The interpreter that owns this state, for the instructions of bytecode, which get the state
        /// alone. It holds no reference.
        var interpreter: Unmanaged<JSInterpreter>?
        /// Its global object, which it holds.
        var globalObject: Unmanaged<JSObject>?
        /// `JSExecutionLimits.maximumCallDepth`, where a call inside of bytecode reads it.
        var maximumCallDepth = Int.max
        /// The table of the functions that carry out the instructions of bytecode.
        var handlers: UnsafePointer<JSHandler>?
        /// The error that has ended the instructions that `execute` ran.
        var failure: (any Error)?
        /// Where the instructions go on in a build that calls them in a loop.
        var resume = JSResumePoint()
        /// Call-count threshold for tiering a function up to the ARM64 baseline JIT.
        /// `UInt32.max` disables JIT tier-up (`.off` or unsupported host).
        var jitThreshold: UInt32 = .max
        /// Call-count threshold for Tier-2 profiling and optimizing compilation.
        /// `UInt32.max` disables Tier-2 (`.off`, `.baseline`, `.force`, or unsupported host).
        var tier2Threshold: UInt32 = .max
    }

    /// Default call-count threshold for Tier-2 optimizing tier-up when `jitMode` is `.auto` or `.tier2`.
    static let defaultTier2Threshold: UInt32 = 512
    /// Maximum speculative Tier-2 deoptimizations before a function stops re-tiering to Tier-2.
    static let tier2MaxDeoptCount: UInt32 = 2

    /// Returns the effective baseline JIT tier-up threshold for a function of `wordCount` bytecode
    /// words. Small and medium functions (`wordCount <= 512`) keep `base` (`256` in `.auto`);
    /// larger functions scale smoothly so cold page-load init routines avoid multi-MB compilation
    /// while genuinely hot loops still compile promptly.
    @inline(__always)
    static func baselineThreshold(base: UInt32, wordCount: Int) -> UInt32 {
        if base == .max || base <= 1 || wordCount <= 512 {
            return base
        }
        let scaled: UInt64
        if wordCount <= 2048 {
            scaled = (UInt64(base) &* UInt64(wordCount)) >> 9
        } else {
            let ratio = UInt64(wordCount) >> 9
            scaled = (UInt64(base) &* ratio &* ratio) >> 2
        }
        return UInt32(min(scaled, UInt64(UInt32.max - 1)))
    }

    /// Returns the effective Tier-2 optimizing JIT tier-up threshold for a function of `wordCount`
    /// bytecode words. Small and medium functions (`wordCount <= 512`) keep `base`
    /// (`defaultTier2Threshold = 512`) unchanged so hot compute loops compile promptly; larger
    /// functions scale smoothly with bytecode size so cold page-load routines avoid premature
    /// Tier-2 compilation.
    @inline(__always)
    static func tier2Threshold(base: UInt32, wordCount: Int) -> UInt32 {
        if base == .max || base <= 1 || wordCount <= 512 {
            return base
        }
        let scaled = (UInt64(base) &* UInt64(wordCount)) >> 9
        return UInt32(min(scaled, UInt64(UInt32.max - 1)))
    }

    let limits: JSExecutionLimits
    let jitMode: JSJITMode
    /// Executable memory pool for baseline JIT code, allocated lazily on first compilation.
    var jitCodePool: JSJITCodePool? = nil
    /// Per-interpreter baseline JIT telemetry counters (zero hot-path cost).
    var jitTelemetry = JSJITTelemetry()
    /// Whether `BROWSER_JS_JIT_STATS=1` was set when this interpreter was initialized.
    let printsJITStats: Bool
    let realm = JSRealm()
    let executionState: UnsafeMutablePointer<ExecutionState>
    let lookupCache = JSLookupCache()
    var lastObjectTag: (tag: JSString, formatted: JSString)?
    var stepsRemaining: Int {
        @inline(__always) get { executionState.pointee.stepsRemaining }
        @inline(__always) set { executionState.pointee.stepsRemaining = newValue }
    }
    var interruptionRequested: (@Sendable () -> Bool)?
    var redactThrownValues = false
    var sourceStack: JSSourceStack? {
        didSet { executionState.pointee.hasSourceStack = sourceStack != nil }
    }
    var captureException: ((JSValue?) -> Void)?
    /// The errors that have entered `finally` blocks of bytecode that are still running, the outermost
    /// first.
    var pendingErrors: [PendingError] = []
    /// What the coroutine that has just handed a value to other code has done.
    var deliveredOutcome = JSCoroutine.Outcome.returned
    var activations = 0
    var callDepth: Int {
        @inline(__always) get { executionState.pointee.callDepth }
        @inline(__always) set { executionState.pointee.callDepth = newValue }
    }
    /// Whether the running code is strict mode code.
    var strict: Bool {
        @inline(__always) get { executionState.pointee.strict }
        @inline(__always) set { executionState.pointee.strict = newValue }
    }
    var nextAsyncModuleOrder = 0
    /// Invalidates cached static binding resolutions when a direct eval changes a scope.
    var bindingEpoch: UInt64 {
        @inline(__always) get { executionState.pointee.bindingEpoch }
        @inline(__always) set { executionState.pointee.bindingEpoch = newValue }
    }
    let globalObjectScopeLayout = JSLayoutToken()
    let globalScopeLayout = JSLayoutToken()

    let objectPrototype: JSObject
    let functionPrototype: JSObject
    let asyncFunctionPrototype: JSObject
    let generatorFunctionPrototype: JSObject
    let asyncGeneratorFunctionPrototype: JSObject
    let asyncIteratorPrototype: JSObject
    let asyncGeneratorPrototypeObject: JSObject
    let arrayPrototype: JSObject
    let stringPrototype: JSObject
    let numberPrototype: JSObject
    let bigIntPrototype: JSObject
    let booleanPrototype: JSObject
    let symbolPrototype: JSObject
    let promisePrototype: JSObject
    let datePrototype: JSObject
    let temporalInstantPrototype: JSObject
    let temporalDurationPrototype: JSObject
    let temporalPlainTimePrototype: JSObject
    let temporalPlainDatePrototype: JSObject
    let temporalPlainDateTimePrototype: JSObject
    let temporalPlainYearMonthPrototype: JSObject
    let temporalPlainMonthDayPrototype: JSObject
    let temporalZonedDateTimePrototype: JSObject
    let regExpPrototype: JSObject
    let arrayBufferPrototype: JSObject
    let typedArrayPrototype: JSObject
    var typedArrayIntrinsics: [JSTypedElementKind: (prototype: JSObject, constructor: JSObject)] = [:]
    let dataViewPrototype: JSObject
    /// The collator of `localeCompare` calls that name no locale.
    var defaultCollator: JSCollator?
    var mapPrototype: JSObject?
    var setPrototype: JSObject?
    let symbols = JSWellKnownSymbols.shared
    let errorPrototype: JSObject
    var nativeErrorPrototypes: [String: JSObject] = [:]
    var objectConstructor: JSObject?
    /// Record built-in prototypes once, before host installation or any script
    /// can redefine the globals. Only a foreign newTarget needs the lookup.
    private(set) var installingIntrinsics = true
    enum IntrinsicName: Hashable {
        case builtin(String)
        case host(JSString, String)
    }
    var intrinsicPrototypes: [IntrinsicName: JSObject] = [:]
    let globalObject: JSObject
    /// The object environment record of the global object. `var` and function declarations live here.
    let globalObjectScope: JSScope
    /// The declarative environment record for global `let` and `const` bindings.
    let globalScope: JSScope
    var evalFunction: JSObject?
    let regExpIntrinsics = JSRegExpIntrinsics()
    let stringIteration = JSStringIteration()
    let collectionIntrinsics = JSCollectionIntrinsics()
    let arrayIntrinsics = JSArrayIntrinsics()
    let enumerationCache = JSEnumerationCache()
    /// Nil while a text is read or written.
    var jsonWorkspace: JSONWorkspace?
    /// `%ThrowTypeError%`.
    var throwTypeError: JSObject?
    /// `%Array.prototype.values%`, which arguments objects share as their iterator method.
    var arrayValues: JSObject?
    var arrayPush: JSObject?
    /// `%TypedArray.prototype.values%`.
    var typedArrayValues: JSObject?
    /// Empty tables of the last parser that built a function, for the next one.
    var spareParserScopes = JSParser.Scopes()
    /// Bounded cache of parsed dynamic functions and `eval` sources for this interpreter.
    let dynamicCodeCache = DynamicCodeCache()
    /// Initial `%ArrayIteratorPrototype%.next`, used to guard fast array destructuring.
    var initialArrayIteratorNext: JSObject?
    var generatorPrototypeObject = JSObject(prototype: nil)
    var promiseConstructor: JSObject?
    var promiseConstructorGuard: JSPropertyGuard?
    var promiseSpeciesGuard: JSPropertyGuard?
    var promiseThenGuard: JSPropertyGuard?
    /// `%ArrayIteratorPrototype%`. Its prototype is `%IteratorPrototype%`.
    var arrayIteratorPrototypeObject = JSObject(prototype: nil)
    /// `%Iterator.prototype%`, and the prototypes of iterator helpers and of `Iterator.from` wrappers.
    var iteratorPrototype = JSObject(prototype: nil)
    /// The method of `iteratorPrototype` that makes an iterator iterable.
    var iteratorIdentity: JSObject?
    var iteratorHelperPrototype = JSObject(prototype: nil)
    var wrappedIteratorPrototype = JSObject(prototype: nil)
    var iteratorConstructor: JSObject?
    var regExpConstructor: JSObject?
    /// Cached `objectPrototype.shapeID` proven free of descriptor keys (`enumerable`, `configurable`,
    /// `value`, `writable`, `get`, `set`) with no prototype, proxy, or host properties.
    var safeDescriptorPrototypeShapeID: UInt32 = 0
    /// Cached `objectPrototype.shapeID` proven to have only writable data properties with no prototype,
    /// proxy, host properties, or intrinsic prototype dispatch.
    var safeAssignPrototypeShapeID: UInt32 = 0
    var legacyMatch = JSRegExpLegacyMatch()
    var makeHostException: ((JSInterpreter, JSHostException) -> JSObject)?
    var hostFunctions: [JSString: ([JSValue]) throws -> JSValue] = [:]
    var dynamicImportHandler: JSDynamicImportHandler?
    var getCodeForEval: ((JSObject) -> String?)?
    var allowsEval: ((JSString, Bool) throws -> Bool)?
    /// A FIFO with a moving read index. Cleared slots release consumed callbacks and reactions eagerly;
    /// compaction only moves the remaining suffix after enough entries have been consumed.
    private var jobs: [JSJob?] = []
    private var nextJobIndex = 0
    private var isPerformingMicrotaskCheckpoint = false
    /// Objects and symbols kept strongly alive for the current execution turn (`[[KeptAlive]]`). The
    /// microtasks that script has queued belong to its turn.
    private var keptObjects: [JSValue] = []
    var promiseRejectionTracker: ((JSPromiseRejectionEvent) -> Void)?

    // The interpreter holds these for its entire lifetime. Enroll them directly
    // so frequent access to prototypes and globals does not pay for weak ARC.
    var permanentObjects: [JSObject] {
        [
            objectPrototype, functionPrototype, asyncFunctionPrototype, arrayPrototype, stringPrototype,
            generatorFunctionPrototype, asyncGeneratorFunctionPrototype, asyncIteratorPrototype,
            asyncGeneratorPrototypeObject,
            numberPrototype, bigIntPrototype, booleanPrototype, symbolPrototype, datePrototype,
            temporalInstantPrototype, temporalDurationPrototype, temporalPlainTimePrototype,
            temporalPlainDatePrototype, temporalPlainDateTimePrototype, temporalPlainYearMonthPrototype,
            temporalPlainMonthDayPrototype, temporalZonedDateTimePrototype,
            regExpPrototype,
            errorPrototype,
            globalObject, promisePrototype, arrayBufferPrototype, typedArrayPrototype, dataViewPrototype,
        ]
    }

    init(limits: JSExecutionLimits) {
        self.limits = limits
        self.jitMode = limits.jitMode
        self.printsJITStats = JSJITTelemetry.isEnabledInEnvironment
        executionState = UnsafeMutablePointer<ExecutionState>.allocate(capacity: 1)
        executionState.initialize(to: ExecutionState())
        executionState.pointee.maximumCallDepth = limits.maximumCallDepth
        let jitThreshold: UInt32
        let tier2Threshold: UInt32
        if !JSJITCodePool.isSupported {
            jitThreshold = .max
            tier2Threshold = .max
        } else {
            switch limits.jitMode {
            case .off:
                jitThreshold = .max
                tier2Threshold = .max
            case .auto:
                jitThreshold = 256
                tier2Threshold = Self.defaultTier2Threshold
            case .baseline:
                jitThreshold = 256
                tier2Threshold = .max
            case .force:
                jitThreshold = 1
                tier2Threshold = .max
            case .tier2:
                jitThreshold = 256
                tier2Threshold = Self.defaultTier2Threshold
            }
        }
        executionState.pointee.jitThreshold = jitThreshold
        executionState.pointee.tier2Threshold = tier2Threshold
        objectPrototype = JSObject(prototype: nil)
        functionPrototype = JSNativeFunction(
            .builtin(constructs: false, initialName: ""),
            body: { _, _, _, _ in .undefined },
            length: 0,
            prototype: objectPrototype
        )
        asyncFunctionPrototype = JSObject(prototype: functionPrototype)
        generatorFunctionPrototype = JSObject(prototype: functionPrototype)
        asyncGeneratorFunctionPrototype = JSObject(prototype: functionPrototype)
        asyncIteratorPrototype = JSObject(prototype: objectPrototype)
        asyncGeneratorPrototypeObject = JSObject(prototype: asyncIteratorPrototype)
        arrayPrototype = JSObject(prototype: objectPrototype, kind: .array)
        stringPrototype = JSObject(prototype: objectPrototype, kind: .string)
        numberPrototype = JSObject(prototype: objectPrototype, kind: .number)
        bigIntPrototype = JSObject(prototype: objectPrototype)
        booleanPrototype = JSObject(prototype: objectPrototype, kind: .boolean)
        symbolPrototype = JSObject(prototype: objectPrototype)
        promisePrototype = JSObject(prototype: objectPrototype)
        datePrototype = JSObject(prototype: objectPrototype)
        temporalInstantPrototype = JSObject(prototype: objectPrototype)
        temporalDurationPrototype = JSObject(prototype: objectPrototype)
        temporalPlainTimePrototype = JSObject(prototype: objectPrototype)
        temporalPlainDatePrototype = JSObject(prototype: objectPrototype)
        temporalPlainDateTimePrototype = JSObject(prototype: objectPrototype)
        temporalPlainYearMonthPrototype = JSObject(prototype: objectPrototype)
        temporalPlainMonthDayPrototype = JSObject(prototype: objectPrototype)
        temporalZonedDateTimePrototype = JSObject(prototype: objectPrototype)
        regExpPrototype = JSObject(prototype: objectPrototype)
        arrayBufferPrototype = JSObject(prototype: objectPrototype)
        typedArrayPrototype = JSObject(prototype: objectPrototype)
        dataViewPrototype = JSObject(prototype: objectPrototype)
        errorPrototype = JSObject(prototype: objectPrototype)
        globalObject = JSObject(prototype: objectPrototype)
        globalObjectScope = JSScope(parent: nil)
        globalScope = JSScope(parent: globalObjectScope)

        stringPrototype.primitive = .string("")
        numberPrototype.primitive = .number(0)
        booleanPrototype.primitive = .boolean(false)
        globalObjectScope.object = globalObject
        globalObjectScope.isVarScope = true
        globalObjectScope.varScopeRaw = Unmanaged.passUnretained(globalObjectScope).toOpaque()
        globalObjectScope.thisValue = .object(globalObject)
        globalObjectScope.layoutID = Unmanaged.passUnretained(globalObjectScopeLayout).toOpaque()
        globalObjectScope.hasDynamicLayout = false
        globalScope.layoutID = Unmanaged.passUnretained(globalScopeLayout).toOpaque()
        globalScope.hasDynamicLayout = false
        for object in permanentObjects {
            object.isIntrinsicPrototype = true
            object.markRegistered()
            object.enter(realm)
            object.useDictionaryProperties()
        }
        globalObjectScope.registeredInRealm = true
        globalScope.registeredInRealm = true
        installIntrinsics()
        installingIntrinsics = false
        realm.prototypeBases = .init(
            ordinary: objectPrototype,
            generator: generatorPrototypeObject,
            asyncGenerator: asyncGeneratorPrototypeObject
        )
        if case .data(.object(let next)) = arrayIteratorPrototypeObject.ownProperty("next")?.slot {
            initialArrayIteratorNext = next
        }
    }

    deinit {
        if printsJITStats {
            fputs("\(jitTelemetry.summaryLine)\n", stderr)
        }
        realm.prototypeBases = nil
        lookupCache.deallocate()
        executionState.pointee.frameStack.deallocate()
        executionState.deinitialize(count: 1)
        executionState.deallocate()
    }

    // MARK: Allocation

    func makeObject(prototype: JSObject?, kind: JSObject.Kind = .ordinary) -> JSObject {
        if kind == .ordinary,
            let pooled = realm.takeOrdinaryObject(
                prototype: prototype,
                shape: realm.shapes.root(.ordinary)
            )
        {
            realm.add(pooled)
            return pooled
        }
        if kind == .array, let prototype,
            let pooled = realm.takeArrayObject(prototype: prototype, shape: realm.shapes.root(.array))
        {
            realm.add(pooled)
            return pooled
        }
        let object = JSObject(prototype: prototype, kind: kind, shapes: realm.shapes)
        realm.add(object)
        return object
    }

    func makeObject() -> JSObject { makeObject(prototype: objectPrototype) }

    /// An ordinary object with a shape of this realm and a buffer that has a value for each slot of it.
    func makeObject(
        shape: JSShape,
        _ slots: UnsafeMutablePointer<JSValue>,
        _ slotClass: UInt8
    ) -> JSObject {
        if let pooled = realm.takeOrdinaryObject(
            prototype: objectPrototype,
            shape: shape,
            slots: slots,
            slotClass: slotClass
        ) {
            realm.add(pooled)
            return pooled
        }
        let object = JSObject(prototype: objectPrototype, shape: shape, slots, slotClass)
        realm.add(object)
        return object
    }

    /// The shapes of arguments objects, by twice the number of arguments plus one for those that have
    /// their function.
    private var argumentsShapes: [JSShape?] = []

    private var scopePool: [JSScope] = []

    func makeScope(parent: JSScope?) -> JSScope {
        if let scope = scopePool.popLast() {
            scope.enter(parent)
            return scope
        }
        return JSScope(parent: parent)
    }

    @inline(__always)
    func setStaticLayout(_ scope: JSScope, _ token: JSLayoutToken) {
        scope.layoutID = Unmanaged.passUnretained(token).toOpaque()
        let parentDynamic =
            scope.parentRaw.map { Unmanaged<JSScope>.fromOpaque($0).takeUnretainedValue().hasDynamicLayout }
            ?? false
        scope.hasDynamicLayout = parentDynamic
    }

    @inline(__always)
    func setStaticLayout(_ scope: JSScope, raw: UnsafeMutableRawPointer, dynamic: Bool = false) {
        scope.layoutID = raw
        let parentDynamic =
            scope.parentRaw.map { Unmanaged<JSScope>.fromOpaque($0).takeUnretainedValue().hasDynamicLayout }
            ?? false
        scope.hasDynamicLayout = parentDynamic || dynamic
    }

    /// A scope that no closure or suspended frame can retain is stack-local.
    /// Returning it to the pool keeps its binding storage for the next call.
    func recycleScopeIfUnregistered(_ scope: JSScope) {
        guard !scope.registeredInRealm, scope.resources.isEmpty else { return }
        scope.reset(keepingNames: false)
        scopePool.append(scope)
    }

    /// Scopes enter the cycle graph only when a closure or suspended frame can
    /// retain them; ordinary call scopes are freed by reference counting.
    func registerScope(_ scope: JSScope) {
        var current: JSScope? = scope
        while let candidate = current, !candidate.registeredInRealm {
            realm.add(candidate)
            current = candidate.parent
        }
    }

    func makeArray(_ values: [JSValue]) -> JSObject {
        let array = makeArray()
        array.appendElements(values)
        return array
    }

    func makeArray() -> JSObject { makePooledArray() }

    /// Fast-path ordinary object allocation from the realm pool.
    @inline(__always)
    func makePooledObject() -> JSObject {
        if let pooled = realm.takeOrdinaryObject(
            prototype: objectPrototype,
            shape: realm.shapes.root(.ordinary)
        ) {
            realm.add(pooled)
            return pooled
        }
        let object = JSObject(prototype: objectPrototype, kind: .ordinary, shapes: realm.shapes)
        realm.add(object)
        return object
    }

    /// Fast-path array allocation from the realm pool.
    @inline(__always)
    func makePooledArray() -> JSObject {
        if let pooled = realm.takeArrayObject(prototype: arrayPrototype, shape: realm.shapes.root(.array)) {
            realm.add(pooled)
            return pooled
        }
        let array = JSObject(prototype: arrayPrototype, kind: .array, shapes: realm.shapes)
        realm.add(array)
        return array
    }

    /// An array of the results of `value`, which must not run a script, for the numbers below `count`.
    @inline(__always)
    func makeArray(count: Int, _ value: (Int) -> JSValue) -> JSObject {
        let array = makeArray()
        array.addElements(count, value)
        return array
    }

    /// An array of `count` values that it takes out of registers.
    func makeArray(taking values: UnsafeMutablePointer<JSValue>, count: Int) -> JSObject {
        let array = makeArray()
        array.moveElements(from: values, count: count)
        values.initialize(repeating: .undefined, count: count)
        return array
    }

    func makeError(_ type: String, _ message: String) -> JSObject {
        let error = makeObject(prototype: nativeErrorPrototypes[type] ?? errorPrototype, kind: .error)
        error.nativeError = JSObject.NativeError(rawValue: type)
        error.defineOwn("message", .hidden(.string(message)))
        captureStack(on: error, name: type, unwinding: true)
        return error
    }

    /// Breaks every reference cycle in the realm. The context cannot evaluate code afterwards, and
    /// objects obtained from it lose their properties. One that never held another object, and so was
    /// never registered, can keep its primitive values. A function that a script defines keeps its
    /// syntax and a scope that is empty.
    ///
    /// A cycle pass that is running on the realm finishes first and then calls this again.
    func releaseObjectGraph() {
        guard !realm.collecting else {
            realm.isReleaseDue = true
            return
        }
        clearKeptObjects()
        discardJobs()
        realm.prototypeBases = nil
        realm.releaseReferences()
        for object in permanentObjects { object.releaseReferences() }
        globalObjectScope.releaseReferences()
        globalScope.releaseReferences()
        nativeErrorPrototypes = [:]
        objectConstructor = nil
        intrinsicPrototypes = [:]
        makeHostException = nil
        hostFunctions = [:]
        dynamicImportHandler = nil
        getCodeForEval = nil
        allowsEval = nil
        evalFunction = nil
        throwTypeError = nil
        arrayValues = nil
        arrayPush = nil
        argumentsShapes = []
        promiseConstructor = nil
        promiseConstructorGuard = nil
        promiseSpeciesGuard = nil
        promiseThenGuard = nil
        iteratorIdentity = nil
        iteratorConstructor = nil
        regExpConstructor = nil
        legacyMatch = JSRegExpLegacyMatch()
        regExpIntrinsics.release()
        stringIteration.release()
        collectionIntrinsics.release()
        arrayIntrinsics.release()
        enumerationCache.release()
        dynamicCodeCache.clear()
        typedArrayValues = nil
        jsonWorkspace = nil
        realm.shapes.close()
    }

    // MARK: Entry points

    func parse(
        _ source: String,
        sourceName: String? = nil,
        sourceStart: JSSourcePosition? = nil,
        goal: JSParser.Goal = .script,
        strict: Bool = false,
        context: JSParser.EvalContext? = nil
    ) throws -> JSProgramNode {
        var hasTaggedTemplate = false
        return try parse(
            source,
            sourceName: sourceName,
            sourceStart: sourceStart,
            goal: goal,
            strict: strict,
            context: context,
            hasTaggedTemplate: &hasTaggedTemplate
        )
    }

    private func parse(
        _ source: String,
        sourceName: String? = nil,
        sourceStart: JSSourcePosition? = nil,
        goal: JSParser.Goal = .script,
        strict: Bool = false,
        context: JSParser.EvalContext? = nil,
        hasTaggedTemplate: inout Bool
    ) throws -> JSProgramNode {
        guard source.utf8.count <= limits.maximumSourceLength else {
            throw JSError.budgetExceeded("source is larger than maximumSourceLength")
        }
        let text = JSCheckedSource(JSSourceText(source), isModule: goal == .module)
        let locations = sourceName.map {
            JSParseLocations(sourceStart ?? JSSourcePosition(address: $0), source: text.text)
        }
        do {
            let parser = JSParser(
                text,
                maximumTokens: limits.maximumTokens,
                strict: strict,
                goal: goal,
                sourceName: sourceName,
                context: context
            )
            swap(&parser.scopes, &spareParserScopes)
            defer {
                parser.scopes.clear(in: parser.checked)
                if parser.scopes.isSmallEnoughToReuse { swap(&parser.scopes, &spareParserScopes) }
            }
            if sourceStack != nil {
                text.locations = locations
                parser.sourcePositions = locations
            }
            let program = try parser.parseProgram()
            hasTaggedTemplate = parser.hasTaggedTemplate
            program.sourceName = sourceName
            return program
        } catch let failure as JSSyntaxFailure {
            guard let locations else { throw failure }
            throw withExtendedLifetime(text) { locations.diagnostic(failure) }
        }
    }

    /// Runs a script in the global scope. Uncaught exceptions surface as `JSThrow` or `JSError`.
    func run(_ program: JSProgramNode, wantsValue: Bool = true) throws -> JSValue {
        beginActivation()
        defer { endActivation() }
        try instantiateGlobalDeclarations(of: program)
        if let value = try run(program.function(JSProgramCode(keepsValue: wantsValue)), in: globalScope) {
            return value
        }
        let saved = beginCode(strict: program.strict, referrer: program.dynamicImportReferrer)
        defer { endCode(saved) }
        if case .normal(let value) = try executeList(program.body, in: globalScope) {
            return value ?? .undefined
        }
        return .undefined
    }

    /// Runs the code of a program in a record that has its names. Returns nil if the evaluator has to do it.
    func run(_ program: JSFunctionNode, in scope: JSScope) throws -> JSValue? {
        guard let code = try compiledCode(for: program) else { return nil }
        let function = makeFunction(program, scope: scope)
        return try run(code, function, this: .undefined, [], newTarget: nil)
    }

    /// Calls a host-retained callback. The outermost invocation starts an execution
    /// budget while nested invocations deliberately retain the existing one.
    func invoke(_ function: JSObject, this receiver: JSValue, _ arguments: [JSValue]) throws -> JSValue {
        try withActivation { try call(.object(function), this: receiver, arguments) }
    }

    func withActivation<T>(_ body: () throws -> T) rethrows -> T {
        beginActivation()
        defer { endActivation() }
        return try body()
    }

    /// Converts an internal failure into the public error type.
    func hostError(for error: Error) -> Error {
        sourceStack?.report(error)
        captureException?(catchValue(for: error))
        if let failure = error as? JSSyntaxFailure { return JSError.syntax(failure.message) }
        guard let thrown = error as? JSThrow else { return error }
        if redactThrownValues { return thrown.value.redactedError }
        if case .object(let object) = thrown.value, object.kind == .error,
            case .string(let name)? = try? get(object, "name"),
            case .string(let message)? = try? get(object, "message")
        {
            switch name {
            case "SyntaxError": return JSError.syntax(message.text)
            case "ReferenceError": return JSError.reference(message.text)
            case "TypeError": return JSError.type(message.text)
            case "RangeError": return JSError.range(message.text)
            default: break
            }
        }
        let text = (try? toString(thrown.value)) ?? thrown.value.description
        return JSError.host("uncaught JavaScript throw: \(text)")
    }

    /// The JavaScript value a `catch` clause receives for a native failure, or nil if it is not catchable.
    func catchValue(for error: Error) -> JSValue? {
        // Most errors are values that a script has thrown or errors of the engine, and a cast that
        // fails is slow.
        let kind = type(of: error)
        if kind == JSThrow.self, let thrown = error as? JSThrow { return thrown.value }
        if kind == JSError.self, let failure = error as? JSError { return errorValue(for: failure) }
        if let exception = error as? JSHostException, let makeHostException {
            return .object(makeHostException(self, exception))
        }
        if let thrown = error as? JSThrow { return thrown.value }
        if let exception = error as? JSHostException { return hostExceptionValue(exception) }
        if let failure = error as? JSSyntaxFailure {
            return .object(makeError("SyntaxError", failure.message))
        }
        return (error as? JSError).flatMap(errorValue)
    }

    private func errorValue(for error: JSError) -> JSValue? {
        switch error {
        case .syntax(let message): return .object(makeError("SyntaxError", message))
        case .reference(let message): return .object(makeError("ReferenceError", message))
        case .type(let message): return .object(makeError("TypeError", message))
        case .range(let message): return .object(makeError("RangeError", message))
        default: return nil
        }
    }

    private func beginActivation() {
        if activations == 0 {
            if executionState.pointee.hasSourceStack {
                sourceStack?.unwinding = nil
                sourceStack?.lastException = nil
            }
            executionState.pointee.stepsRemaining = limits.maximumSteps
            executionState.pointee.stackLimit = NativeStackLimit()
        }
        activations += 1
    }

    private func endActivation() {
        activations -= 1
        if activations == 0 {
            if !pendingErrors.isEmpty { pendingErrors.removeAll() }
            executionState.pointee.frameStack.trim()
            realm.finishRegistration()
            if pendingJobCount == 0 { clearKeptObjects() }
        }
    }

    func addToKeptObjects(_ value: JSValue) {
        if activations > 0 {
            keptObjects.append(value)
        }
    }

    func clearKeptObjects() {
        if !keptObjects.isEmpty {
            keptObjects.removeAll(keepingCapacity: false)
        }
    }

    func checkStack() throws {
        guard executionState.pointee.stackLimit.hasSpace else {
            throw JSError.range("native stack nesting is too deep")
        }
    }

    /// A step can run the cycle collector. Finish any borrowed access to
    /// object or binding storage before calling it.
    @inline(__always) func step() throws {
        let remaining = executionState.pointee.stepsRemaining
        guard remaining > 0 else { throw JSError.budgetExceeded("maximumSteps reached") }
        // Poll at bounded intervals to keep host synchronization off the hot path.
        if remaining & 63 == 0 {
            try checkPeriodicGuards(remaining)
        }
        executionState.pointee.stepsRemaining = remaining &- 1
    }

    /// The steps of an operation that visits `count` elements at once.
    func step(count: Int) throws {
        guard count > 0 else { return }
        let remaining = executionState.pointee.stepsRemaining
        guard remaining >= count else {
            executionState.pointee.stepsRemaining = 0
            throw JSError.budgetExceeded("maximumSteps reached")
        }
        // Each step polls at its interval. Together they poll once, at the widest interval they reach.
        let rest = remaining - count
        if remaining >> 6 != rest >> 6 {
            try checkPeriodicGuards(remaining & (remaining >> 8 != rest >> 8 ? ~255 : ~63))
        }
        executionState.pointee.stepsRemaining = rest
    }

    /// The steps of a group of statements or operations, before any of them has an effect. A
    /// compiled function charges its unconditional statements and one step more when it starts, and
    /// a loop does the same each time it jumps back.
    @inline(__always) func charge(_ steps: Int) throws {
        let remaining = executionState.pointee.stepsRemaining
        // Otherwise the group reaches the next poll or the end of the budget.
        guard remaining & 63 >= steps else { return try chargeSlowly(steps) }
        executionState.pointee.stepsRemaining = remaining &- steps
    }

    @inline(never)
    private func chargeSlowly(_ steps: Int) throws {
        if executionState.pointee.hasUnwinding { endUnwinding() }
        try step(count: steps)
    }

    /// Forgets the error that a function has caught in the meantime.
    @inline(never)
    func endUnwinding() { sourceStack?.unwinding = nil }

    /// Compiles `code` with the ARM64 baseline JIT into `jitCodePool`, caching the entry point
    /// and bytecode-word offset map on `code`. Returns the compiled entry point or `nil`.
    @inline(never)
    func compileForJIT(_ code: JSBytecode) -> UnsafeRawPointer? {
        if let entry = code.jitEntry { return entry }
        guard !code.jitAttempted else { return nil }
        code.jitAttempted = true
        guard jitMode != .off, JSJITCodePool.isSupported else { return nil }
        let startNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let outcome = JSBaselineCompiler.compile(
            code,
            checkEligibility: jitMode == .auto || jitMode == .baseline || jitMode == .tier2
        ) {
            if let existing = jitCodePool { return existing }
            let created = JSJITCodePool()
            jitCodePool = created
            return created
        }
        let elapsedNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- startNs
        switch outcome {
        case .skipped:
            jitTelemetry.skippedFunctions &+= 1
            jitTelemetry.compileTimeNanoseconds &+= elapsedNs
            return nil
        case .failed:
            jitTelemetry.compileTimeNanoseconds &+= elapsedNs
            return nil
        case .compiled(let compiled):
            jitTelemetry.compiledFunctions &+= 1
            jitTelemetry.emittedCodeBytes &+= compiled.codeBytes
            jitTelemetry.compileTimeNanoseconds &+= elapsedNs
            code.jitCodePool = jitCodePool
            code.jitOffsets = compiled.offsets
            code.jitEntry = compiled.entry
            return compiled.entry
        }
    }

    /// Attempts Tier-2 optimizing compilation for `code` when `jitMode` enables Tier-2 (`.auto` or
    /// `.tier2`) and `code` has not exceeded its speculative deoptimization limit.
    ///
    /// Builds pruned SSA IR from `code` and `code.tier2Feedback`, runs the Tier-2 optimizer pipeline
    /// (speculative inlining, type specialization, GVN, LICM, scalar replacement, DCE), allocates
    /// registers, and emits native ARM64 machine code + `JSJITDeoptTable` into `jitCodePool`.
    @inline(never)
    func compileForTier2JIT(_ code: JSBytecode, disableOnReject: Bool = true) -> UnsafeRawPointer? {
        if let entry = code.jitTier2Entry { return entry }
        guard jitMode == .auto || jitMode == .tier2, JSJITCodePool.isSupported else { return nil }
        guard code.tier2DeoptCount < Self.tier2MaxDeoptCount else { return nil }
        #if arch(arm64) && os(macOS)
            let staticInfo = Tier2Codegen.staticProfileInfo(code)
            guard staticInfo.eligible else {
                code.tier2DeoptCount = Self.tier2MaxDeoptCount
                return nil
            }
            let fb = code.ensureTier2Feedback()
            fb.cachedMayBeEligible = true
            fb.cachedLoopCount = staticInfo.loopCount
            defer { fb.clearTransientCallees() }
            guard !fb.tier2Disabled else { return nil }
            // Loop-free functions require callee feedback from a profiling burst before compiling;
            // skip premature sample-0 attempts triggered by Tier-1 slow-call deopt.
            if fb.profileSamples == 0 && staticInfo.loopCount == 0 {
                return nil
            }
            fb.lastCompileAttemptSample = fb.profileSamples
            fb.ordinaryRootShapeID = realm.shapes.root(.ordinary).id
            fb.arrayPrototypeShapeID = arrayPrototype.shapeID
            fb.stringPrototypeShapeID = stringPrototype.shapeID
            fb.transientStringPrototype = Unmanaged.passUnretained(stringPrototype)
            if case .data(.object(let objectCtor))? = globalObject.ownProperty("Object")?.slot,
                case .data(.object(let keysFn))? = objectCtor.ownProperty("keys")?.slot,
                let keysDirect = keysFn.directBody
            {
                fb.objectKeysDirectPtr = unsafeBitCast(keysDirect, to: UInt64.self)
            } else {
                fb.objectKeysDirectPtr = 0
            }
            if case .data(.object(let pushFn))? = arrayPrototype.ownProperty("push")?.slot,
                let pushDirect = pushFn.directBody,
                unsafeBitCast(pushDirect, to: UInt64.self)
                    == unsafeBitCast(JSArrayDirect.push, to: UInt64.self)
            {
                fb.arrayPushDirectPtr = unsafeBitCast(pushDirect, to: UInt64.self)
            } else {
                fb.arrayPushDirectPtr = 0
            }
            if case .data(.object(let popFn))? = arrayPrototype.ownProperty("pop")?.slot,
                let popDirect = popFn.directBody,
                unsafeBitCast(popDirect, to: UInt64.self) == unsafeBitCast(JSArrayDirect.pop, to: UInt64.self)
            {
                fb.arrayPopDirectPtr = unsafeBitCast(popDirect, to: UInt64.self)
            } else {
                fb.arrayPopDirectPtr = 0
            }
            let preIR = Tier2Codegen.preIRCheck(code, feedback: fb)
            switch preIR {
            case .eligible:
                break
            case .rejectPermanent:
                fb.tier2Disabled = true
                code.tier2DeoptCount = Self.tier2MaxDeoptCount
                code.tier2Feedback = nil
                return nil
            case .rejectTemporary:
                if fb.profileSamples > 0 && disableOnReject {
                    fb.tier2Disabled = true
                    code.tier2DeoptCount = Self.tier2MaxDeoptCount
                    code.tier2Feedback = nil
                }
                return nil
            }
            let startNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            guard case .success(var ir) = Tier2IRBuilder.build(code: code, feedback: fb) else {
                let elapsedNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- startNs
                jitTelemetry.tier2RejectedFunctions &+= 1
                jitTelemetry.tier2RejectedNanoseconds &+= elapsedNs
                jitTelemetry.compileTimeNanoseconds &+= elapsedNs
                fb.tier2Disabled = true
                code.tier2DeoptCount = Self.tier2MaxDeoptCount
                code.tier2Feedback = nil
                return nil
            }
            Tier2Optimizer.optimize(
                &ir,
                feedback: fb,
                preInlineBailout: { !Tier2Codegen.isPotentiallyEligibleBeforeInline($0) },
                earlyBailout: { !Tier2Codegen.isPotentiallyEligibleAfterInline($0) },
                postSpecializeBailout: { !Tier2Codegen.isPotentiallyEligibleAfterSpecialize($0) }
            )
            guard Tier2Codegen.isEligible(ir) else {
                let elapsedNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- startNs
                jitTelemetry.tier2RejectedFunctions &+= 1
                jitTelemetry.tier2RejectedNanoseconds &+= elapsedNs
                jitTelemetry.compileTimeNanoseconds &+= elapsedNs
                // Determine whether this rejection is permanent (no additional profiling samples
                // could turn blocked loops into clean compute loops). Only disable after at least
                // one profiling burst (`fb.profileSamples > 0`) so sample-0 Tier-1 deopt attempts
                // never prematurely disable functions that still need callee/constructor/setter
                // profiling.
                if fb.profileSamples > 0 {
                    var allLoopsPermanentlyBlocked = !ir.loops.isEmpty
                    var hasNonNumericLoopOp = false
                    var hasTypedArray = false
                    var maxLoopDepth = 0
                    var permanentDirtyByDepth: [Int: Int] = [:]

                    for loop in ir.loops {
                        maxLoopDepth = max(maxLoopDepth, loop.depth)
                        var loopBlocked = false
                        for bID in loop.bodyBlockIDs {
                            guard let bIdx = ir.blockIndex(for: bID) else { continue }
                            let isOwnDepth = ir.blocks[bIdx].loopDepth == loop.depth
                            for inst in ir.blocks[bIdx].instructions {
                                var isPermanentDirty = false
                                switch inst.op {
                                case .callGeneric(_, _, _, _, _, _, _, _, let dID):
                                    let snap = ir.deoptSnapshots[dID]
                                    if snap.inlineDepth > 0 {
                                        if let calleeFB = snap.calleeCode.tier2Feedback,
                                            calleeFB.hasAnyCalleeObservation(at: inst.bytecodeWord),
                                            calleeFB.monomorphicCallee(at: inst.bytecodeWord) == nil,
                                            calleeFB.monomorphicNativeDirect(at: inst.bytecodeWord) == nil
                                        {
                                            isPermanentDirty = true
                                        }
                                    } else if fb.hasAnyCalleeObservation(at: inst.bytecodeWord),
                                        fb.monomorphicCallee(at: inst.bytecodeWord) == nil,
                                        fb.monomorphicNativeDirect(at: inst.bytecodeWord) == nil
                                    {
                                        isPermanentDirty = true
                                    }
                                case .callDirect:
                                    isPermanentDirty = true
                                case .genericAdd(_, _, let dID), .genericSub(_, _, let dID),
                                    .genericMul(_, _, let dID), .genericDiv(_, _, let dID),
                                    .genericRem(_, _, let dID), .genericPow(_, _, let dID),
                                    .genericNeg(_, let dID), .genericBitOp(_, _, _, let dID),
                                    .genericBitNot(_, let dID), .genericCmp(_, _, _, let dID):
                                    if let opFB = ir.deoptSnapshots[dID].calleeCode.tier2Feedback {
                                        let mask: IRTypeMask = opFB.observedTypes(at: inst.bytecodeWord)
                                        if !mask.isEmpty && !mask.isOnlyNumber {
                                            hasNonNumericLoopOp = true
                                            isPermanentDirty = true
                                        }
                                    }
                                case .toNumber(_, let dID):
                                    if let opFB = ir.deoptSnapshots[dID].calleeCode.tier2Feedback {
                                        let mask: IRTypeMask = opFB.observedTypes(at: inst.bytecodeWord)
                                        if !mask.isEmpty && !mask.isOnlyNumber && !mask.isOnlyString {
                                            hasNonNumericLoopOp = true
                                            isPermanentDirty = true
                                        }
                                    }
                                case .runtimeFallback(let w, _, _):
                                    if let op = code.instruction(at: w)?.opcode {
                                        switch op {
                                        case .iteratorNext, .forInStart, .forInNext,
                                            .deleteMember, .deleteVariable, .dispose, .getDisposer,
                                            .newRegExp, .defineComputedProperty, .typeOf,
                                            .typeOfVariable, .isIn,
                                            .beginClass, .finishClass, .classKey:
                                            isPermanentDirty = true
                                        default:
                                            break
                                        }
                                    }
                                case .loadTypedElem, .storeTypedElem:
                                    hasTypedArray = true
                                default:
                                    break
                                }
                                if isPermanentDirty {
                                    loopBlocked = true
                                    if isOwnDepth {
                                        permanentDirtyByDepth[loop.depth, default: 0] += 1
                                    }
                                }
                            }
                        }
                        if !loopBlocked {
                            allLoopsPermanentlyBlocked = false
                        }
                    }
                    var outerPermanentDirty = 0
                    for (d, count) in permanentDirtyByDepth where d < maxLoopDepth {
                        outerPermanentDirty += count
                    }
                    let outerBlockedTooDirty =
                        !ir.loops.isEmpty && outerPermanentDirty > 4 && !hasTypedArray
                    if disableOnReject || allLoopsPermanentlyBlocked || hasNonNumericLoopOp
                        || outerBlockedTooDirty
                    {
                        fb.tier2Disabled = true
                        code.tier2DeoptCount = Self.tier2MaxDeoptCount
                        code.tier2Feedback = nil
                    }
                }
                return nil
            }
            let pool: JSJITCodePool
            if let existing = jitCodePool {
                pool = existing
            } else {
                let created = JSJITCodePool()
                jitCodePool = created
                pool = created
            }
            guard let compiled = Tier2Codegen.compile(ir, into: pool) else {
                let elapsedNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- startNs
                jitTelemetry.tier2RejectedFunctions &+= 1
                jitTelemetry.tier2RejectedNanoseconds &+= elapsedNs
                jitTelemetry.compileTimeNanoseconds &+= elapsedNs
                fb.tier2Disabled = true
                code.tier2DeoptCount = Self.tier2MaxDeoptCount
                code.tier2Feedback = nil
                return nil
            }
            var guardedShapeIDs = Set<UInt32>()
            for blk in ir.blocks {
                for inst in blk.instructions {
                    switch inst.op {
                    case .guardShape(_, let sID, _):
                        guardedShapeIDs.insert(sID)
                    case .guardObjectProtoShape(let sID, _):
                        guardedShapeIDs.insert(sID)
                    case .guardStringProtoDirect(let sID, _, _, _):
                        guardedShapeIDs.insert(sID)
                    case .checkShape(_, let sID, let pSID):
                        guardedShapeIDs.insert(sID)
                        if let pSID { guardedShapeIDs.insert(pSID) }
                    case .guardProtoChain(_, let entry, _):
                        guardedShapeIDs.insert(entry.receiverShapeID)
                        for h in 0..<Int(entry.depth) { guardedShapeIDs.insert(entry.hop(at: h)) }
                    case .addOwnSlot(
                        _,
                        _,
                        let beforeID,
                        let afterID,
                        _,
                        let depth,
                        let h0,
                        let h1,
                        let h2,
                        let h3,
                        let h4,
                        _,
                        _,
                        _
                    ):
                        guardedShapeIDs.insert(beforeID)
                        guardedShapeIDs.insert(afterID)
                        let hops = [h0, h1, h2, h3, h4]
                        for h in 0..<min(Int(depth), 5) { guardedShapeIDs.insert(hops[h]) }
                    case .allocConstructed(_, _, let initialShapeID, _):
                        guardedShapeIDs.insert(initialShapeID)
                    case .loadPolySlot(_, let entries, _):
                        for entry in entries {
                            guardedShapeIDs.insert(entry.receiverShapeID)
                            for h in 0..<Int(entry.depth) { guardedShapeIDs.insert(entry.hop(at: h)) }
                        }
                    default:
                        break
                    }
                }
            }
            if !guardedShapeIDs.isEmpty {
                fb.retainedShapes = realm.shapes.lookupShapes(ids: guardedShapeIDs)
            }
            let elapsedNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- startNs
            jitTelemetry.tier2CompiledFunctions &+= 1
            jitTelemetry.tier2InlinedCalls &+= compiled.inlinedCalls
            jitTelemetry.emittedCodeBytes &+= compiled.codeBytes
            jitTelemetry.compileTimeNanoseconds &+= elapsedNs
            if let existingPool = code.jitCodePool,
                !fb.retainedCodePools.contains(where: { $0 === existingPool })
            {
                fb.retainedCodePools.append(existingPool)
            }
            if !fb.retainedCodePools.contains(where: { $0 === pool }) {
                fb.retainedCodePools.append(pool)
            }
            code.jitCodePool = pool
            code.jitTier2DeoptTable = compiled.deoptTable
            code.jitTier2Entry = compiled.entry
            if let existingTier1 = code.jitEntry {
                fb.savedTier1Entry = existingTier1
                code.jitEntry = nil
            }
            return compiled.entry
        #else
            return nil
        #endif
    }

    @inline(never) private func checkPeriodicGuards(_ remaining: Int) throws {
        try checkStack()
        if remaining & 255 == 0, interruptionRequested?() == true {
            throw JSError.budgetExceeded("execution interrupted")
        }
        if activations > 0, realm.isDueForCollection {
            // Active frames hold retains outside the graph. Treat host caches
            // as roots until their callbacks have finished unwinding.
            realm.collectCycles(in: self, cache: nil)
        }
    }

    // MARK: Jobs

    func enqueueCallbackJob(_ callback: JSObject, this receiver: JSValue, arguments: [JSValue]) throws {
        try enqueueJob(.callback(callback, receiver, arguments))
    }

    func enqueueHostMicrotask(_ operation: @escaping () throws -> Void) throws {
        try enqueueJob(.hostMicrotask(operation))
    }

    func enqueuePromiseReaction(_ reaction: JSPromiseReaction, argument: JSValue) throws {
        try enqueueJob(.promiseReaction(reaction, argument))
    }

    /// Enqueues the job of a handler that one reaction carries out for both ways to settle.
    func enqueue(_ handler: JSReactionHandler, _ operation: JSIteratorOperation, _ value: JSValue) throws {
        switch handler {
        case .resume(let coroutine): try enqueueJob(.resume(coroutine, operation, value))
        case .unwrap(let step): try enqueueJob(.unwrap(step, operation, value))
        case .none, .function: assertionFailure("these take a reaction for each way")
        }
    }

    func enqueuePromiseResolveThenable(_ promise: JSObject, thenable: JSObject, then: JSObject) throws {
        try enqueueJob(.promiseResolveThenable(promise, thenable, then, activeReferrer))
    }

    private func enqueueJob(_ job: JSJob) throws {
        guard pendingJobCount < limits.maximumQueuedJobs else {
            throw JSError.budgetExceeded("maximumQueuedJobs reached")
        }
        jobs.append(job)
    }

    func discardJobs() {
        promiseRejectionTracker = nil
        jobs.removeAll()
        nextJobIndex = 0
    }

    var pendingJobCount: Int { jobs.count - nextJobIndex }

    private func dequeueJob() -> JSJob? {
        guard nextJobIndex < jobs.count else { return nil }
        let job = jobs[nextJobIndex]
        jobs[nextJobIndex] = nil
        nextJobIndex += 1
        if nextJobIndex >= 256, nextJobIndex * 2 >= jobs.count {
            jobs.removeFirst(nextJobIndex)
            nextJobIndex = 0
        }
        return job
    }

    func performMicrotaskCheckpoint(onUncaught: (JSError) -> Void) -> JSJobCheckpoint {
        guard !isPerformingMicrotaskCheckpoint else {
            return JSJobCheckpoint(
                jobsRun: 0,
                pendingJobs: pendingJobCount + realm.pendingFinalizationCount,
                uncaughtErrors: [],
                reachedJobLimit: false
            )
        }

        isPerformingMicrotaskCheckpoint = true
        beginActivation()
        defer {
            endActivation()
            isPerformingMicrotaskCheckpoint = false
        }

        var jobsRun = 0
        var uncaughtErrors: [JSError] = []
        while jobsRun < limits.maximumJobsPerCheckpoint {
            let job: JSJob
            if let queued = dequeueJob() {
                job = queued
            } else if let cleanup = realm.takeNextFinalizationCleanup() {
                job = .callback(cleanup.callback, .undefined, [cleanup.heldValue])
            } else {
                break
            }
            // A job can register a short-lived finalization target. Let it
            // die before choosing the next cleanup or counting pending jobs.
            defer { realm.finishRegistration() }
            sourceStack?.unwinding = nil
            jobsRun += 1
            do {
                try run(job)
            } catch {
                let publicError =
                    hostError(for: error) as? JSError
                    ?? JSError.host(String(describing: error))
                uncaughtErrors.append(publicError)
                onUncaught(publicError)
                // A budget breach cannot safely resume the interrupted job. Keep every later job for
                // the next host checkpoint, which receives a fresh shared execution budget.
                if case .budgetExceeded = publicError { break }
            }
        }
        let remaining = pendingJobCount + realm.pendingFinalizationCount
        return JSJobCheckpoint(
            jobsRun: jobsRun,
            pendingJobs: remaining,
            uncaughtErrors: uncaughtErrors,
            reachedJobLimit: jobsRun == limits.maximumJobsPerCheckpoint && remaining > 0
        )
    }

    @inline(__always)
    static func packedEqual(_ left: PackedASCII, _ right: PackedASCII) -> Bool {
        left.length == right.length && left.word0 == right.word0 && left.word1 == right.word1
    }

    /// Reads a named property for code that keeps no cache at the site.
    @inline(__always)
    func getNamed(_ base: JSValue, _ name: JSString, packed: PackedASCII?) throws -> JSValue {
        if case .object(let object) = base, let packed {
            return try getNamed(object, name, packed: packed, receiver: base)
        }
        return try getValue(base, .string(name), packed: packed)
    }

    // MARK: Property access

    func prototype(of object: JSObject) -> JSObject? {
        guard object.usesIntrinsicPrototype else { return object.prototype }
        return object.isCallable ? functionPrototype : objectPrototype
    }

    func get(_ object: JSObject, _ key: String) throws -> JSValue {
        try get(object, .string(key), receiver: .object(object))
    }

    func get(_ object: JSObject, _ key: JSPropertyKey) throws -> JSValue {
        try get(object, key, receiver: .object(object))
    }

    func get(_ object: JSObject, _ key: String, receiver: JSValue) throws -> JSValue {
        try get(object, .string(key), receiver: receiver)
    }

    func get(_ object: JSObject, _ key: JSPropertyKey, receiver: JSValue, packed: PackedASCII? = nil) throws
        -> JSValue
    {
        var current: JSObject? = object
        // Pack a short name once for the whole chain, including lazy host prototypes.
        if case .string(let name) = key, let packed = packed ?? name.packedASCII {
            while let holder = current, holder.storesName(packed) {
                if let property = holder.packedProperty(name, packed) {
                    return try read(property.slot, receiver: receiver)
                }
                current = prototype(of: holder)
            }
            if current == nil { return .undefined }
        }
        while let holder = current {
            if let proxy = holder.proxy { return try get(proxy: proxy, key, receiver: receiver) }
            // A typed array answers for every canonical number, so its prototypes are not asked.
            if let integerIndex = integerIndexedProperty(holder, key) {
                guard case .index(let index) = integerIndex else { return .undefined }
                return try typedArrayGet(holder, index: index)
            }
            if let property = holder.ownProperty(key) {
                return try read(property.slot, receiver: receiver)
            }
            current = prototype(of: holder)
        }
        return .undefined
    }

    @inline(__always)
    private func read(_ slot: JSProperty.Slot, receiver: JSValue) throws -> JSValue {
        switch slot {
        case .data(let value): return value
        case .accessor(let getter, _):
            guard let getter else { return .undefined }
            return try callAccessor(getter, receiver: receiver)
        case .host(let accessor): return realm.adopt(accessor.getter())
        }
    }

    func callAccessor(_ getter: JSObject, receiver: JSValue) throws -> JSValue {
        if let direct = getter.directBody {
            var result = JSValue.undefined
            var window = (JSValue.object(getter), receiver)
            let isDone = withUnsafePointer(to: &window) {
                direct(
                    UnsafeRawPointer($0) + 2 * MemoryLayout<JSValue>.stride,
                    0,
                    &result,
                    Unmanaged.passUnretained(self).toOpaque()
                )
            }
            if isDone { return result }
        }
        if let body = getter.builtinBody {
            try checkStack()
            return try body(self, receiver, UnsafeBufferPointer(start: nil, count: 0), nil)
        }
        return try callBack(.object(getter), this: receiver, count: 0) { _ in .undefined }
    }

    /// Invokes a setter with a single argument without allocating a Swift argument array.
    func callSetter(_ setter: JSObject, receiver: JSValue, _ value: JSValue) throws {
        if let code = setter.enteredCode {
            _ = try code._withUnsafeGuaranteedRef { code in
                let count = code.entry.takesEveryArgument ? 1 : min(1, code.parameterCount)
                return try run(code, setter, count: count) { registers in
                    if count > 0 { registers.initialize(to: value) }
                    return receiver
                }
            }
            return
        }
        if let node = setter.asFunction?.node, node.kind == .normal, let code = try enterableCode(of: setter)
        {
            _ = try code._withUnsafeGuaranteedRef { code in
                let count = code.entry.takesEveryArgument ? 1 : min(1, code.parameterCount)
                return try run(code, setter, count: count) { registers in
                    if count > 0 { registers.initialize(to: value) }
                    return receiver
                }
            }
            return
        }
        _ = try call(.object(setter), this: receiver, [value])
    }

    /// `GetV`: reads a property of any value that is not `undefined` or `null`.
    func getValue(_ base: JSValue, _ key: String) throws -> JSValue {
        try getValue(base, JSPropertyKey.string(key))
    }

    /// A numeric element key has no observable key conversion for ordinary
    /// integer indexes. Accessing dense array elements and typed-array views
    /// directly avoids allocating a canonical property-name string.
    @inline(__always)
    func integerElementIndex(_ key: JSValue) -> Int? {
        guard case .number(let number) = key, number >= 0, number < 4_294_967_295,
            number.rounded(.towardZero) == number
        else { return nil }
        return Int(number)
    }

    /// Returns nil when the ordinary property path must handle the access.
    func fastGetElement(_ base: JSValue, _ key: JSValue) throws -> JSValue? {
        guard let index = integerElementIndex(key) else { return nil }
        switch base {
        case .object(let object):
            if object.isProxy { return nil }
            if object.kind == .array, index < object.elements.count { return object.elements[index] }
            if object.kind == .typedArray, let view = object.typedArray {
                guard !view.isOutOfBounds, index < view.length else { return .undefined }
                return try view.elementKind.read(
                    from: view.buffer,
                    at: view.byteOffset + index * view.elementKind.byteWidth
                )
            }
            if object.kind == .arguments { return try fastArrayLikeElement(object, index: index) }
            if object.storesIntegerNames, let packed = PackedASCII.integer(index) {
                return object.storedData(packed: packed)
            }
            return nil
        case .string(let text):
            guard let character = text.character(at: index) else { return nil }
            return .string(character)
        default:
            return nil
        }
    }

    /// Returns nil when the ordinary property path must handle the assignment.
    func fastPutElement(_ base: JSValue, _ key: JSValue, _ value: JSValue) throws -> Bool? {
        guard let index = integerElementIndex(key), case .object(let object) = base, !object.isProxy
        else { return nil }
        if object.kind == .array {
            if object.replaceElement(at: index, with: value) { return true }
            if index == object.elements.count, appendsPlainly(1, to: object) {
                object.appendElement(value)
                return true
            }
        }
        if object.kind == .typedArray, let view = object.typedArray, !view.isOutOfBounds, index < view.length
        {
            if !view.elementKind.isBigInt, case .number = value {
                try view.elementKind.write(
                    value,
                    to: view.buffer,
                    at: view.byteOffset + index * view.elementKind.byteWidth
                )
                return true
            }
            _ = try typedArraySet(object, index: index, value: value)
            return true
        }
        if object.storesIntegerNames, let packed = PackedASCII.integer(index),
            assignOrdinaryData(
                object,
                JSString.unpackPackedASCII(packed),
                packed: packed,
                value,
                origin: .data
            )
        {
            return true
        }
        return nil
    }

    /// The object from which a primitive value inherits. Nil for objects and for values without one.
    func primitivePrototype(of base: JSValue) -> JSObject? {
        switch base {
        case .string: stringPrototype
        case .number: numberPrototype
        case .bigInt: bigIntPrototype
        case .boolean: booleanPrototype
        case .symbol: symbolPrototype
        case .object, .undefined, .null: nil
        }
    }

    func getValue(_ base: JSValue, _ key: JSPropertyKey, packed: PackedASCII? = nil) throws -> JSValue {
        switch base {
        case .object(let object): return try get(object, key, receiver: base, packed: packed)
        case .string(let text):
            if case .string(let name) = key {
                if name == "length" { return .number(Double(text.length)) }
                if let index = JSObject.arrayIndex(name), let unit = text.character(at: index) {
                    return .string(unit)
                }
            }
            return try get(stringPrototype, key, receiver: base, packed: packed)
        case .number: return try get(numberPrototype, key, receiver: base, packed: packed)
        case .bigInt: return try get(bigIntPrototype, key, receiver: base, packed: packed)
        case .boolean: return try get(booleanPrototype, key, receiver: base, packed: packed)
        case .symbol: return try get(symbolPrototype, key, receiver: base, packed: packed)
        case .undefined, .null:
            throw JSError.type("cannot read property '\(key)' of \(base.description)")
        }
    }

    func hasProperty(_ object: JSObject, _ key: String) throws -> Bool {
        try hasProperty(object, JSPropertyKey.string(key))
    }

    @inline(__always)
    func hasProperty(_ object: JSObject, _ identifier: JSIdentifier) throws -> Bool {
        var current: JSObject? = object
        while let holder = current {
            if let proxy = holder.proxy {
                return try hasProperty(proxy: proxy, JSPropertyKey.string(JSString(identifier.name)))
            }
            if let fast = holder.fastContainsOwn(identifier) {
                if fast { return true }
            } else if holder.ownProperty(identifier.name) != nil {
                return true
            }
            current = prototype(of: holder)
        }
        return false
    }

    func hasProperty(_ object: JSObject, _ key: JSPropertyKey) throws -> Bool {
        if let integerIndex = integerIndexedProperty(object, key) {
            guard case .index(let index) = integerIndex else { return false }
            guard let view = object.typedArray else { return false }
            return !view.isOutOfBounds && index < view.length
        }
        var current: JSObject? = object
        while let holder = current {
            if let proxy = holder.proxy { return try hasProperty(proxy: proxy, key) }
            if let fast = holder.fastContainsOwn(key) {
                if fast { return true }
            } else if holder.ownProperty(key) != nil {
                return true
            }
            current = prototype(of: holder)
        }
        return false
    }

    /// `OrdinarySet`. Returns false when the assignment is rejected.
    func set(_ object: JSObject, _ key: String, _ value: JSValue, receiver: JSValue) throws -> Bool {
        try set(object, JSPropertyKey.string(key), value, receiver: receiver)
    }

    /// Assigns an existing own data property, such as a global variable.
    @inline(never)
    func overwriteOwnData(_ object: JSObject, _ identifier: JSIdentifier, _ value: JSValue) -> Bool {
        object.fastSetOwnData(identifier, value)
    }

    /// Assigns an existing own writable data property or adds a new plain data property for an
    /// already-packed ASCII key without retaining `base`, `key`, or `value` on the fast path.
    /// Returns false when `OrdinarySet` must decide.
    @inline(never)
    func assignPackedElement(
        _ object: JSObject,
        _ packed: PackedASCII,
        _ value: UnsafePointer<JSValue>
    ) -> Bool {
        guard object.storesName(packed) else { return false }
        if let index = object.shape.index(packed: packed) {
            let property = object.shape.property(at: index)
            guard property.attributes.isData, property.attributes.contains(.writable) else { return false }
            let target = object.cachedStorage(at: property.slot)
            if target.words.pointee.isReferenceFree, value.words.pointee.isReferenceFree {
                target.words.pointee = value.words.pointee
            } else {
                object.replaceCachedData(
                    at: property.slot,
                    of: JSString.unpackPackedASCII(packed),
                    value.pointee
                )
            }
            return true
        }
        guard object.hostProperties?.lazy == nil, object.extensible else { return false }
        guard !object.usesIntrinsicPrototype else { return false }
        var current = object.prototypeRef
        while let holderRef = current {
            let step = holderRef._withUnsafeGuaranteedRef { holder -> (Bool, Bool, Unmanaged<JSObject>?) in
                guard !holder.usesIntrinsicPrototype, let result = holder.allowsShadowing(packed: packed)
                else { return (false, false, nil) }
                return (result.found, result.allowed, result.found ? nil : holder.prototypeRef)
            }
            guard step.1 else { return false }
            if step.0 { break }
            current = step.2
        }
        object.appendPlainData(packed: packed, value, origin: .data)
        return true
    }

    /// Assigns an own writable data property that an object stores, or adds the one
    /// that the assignment creates. Returns false without side effects when
    /// `OrdinarySet` must decide. It stays out of line so callers that recurse do
    /// not reserve stack space for it.
    @inline(never)
    func assignOrdinaryData(
        _ object: JSObject,
        _ name: JSString,
        packed: PackedASCII?,
        _ value: JSValue,
        origin: JSKeyOrigin = .fixed
    ) -> Bool {
        let packed = packed ?? name.packedASCII
        switch object.replaceData(name, packed: packed, value) {
        case .stored: return true
        case .undecided: return false
        case .absent: break
        }
        var current = prototype(of: object)
        while let holder = current {
            guard let (found, allowed) = holder.allowsShadowing(name, packed), allowed else { return false }
            if found { break }
            current = prototype(of: holder)
        }
        object.appendData(name, value, origin: origin)
        return true
    }

    @inline(never)
    private func assignOrdinaryData(
        _ object: JSObject,
        _ key: JSPropertyKey,
        _ value: JSValue,
        receiver: JSValue,
        origin: JSKeyOrigin
    ) -> Bool {
        guard case .object(let target) = receiver, target === object, case .string(let name) = key
        else { return false }
        return assignOrdinaryData(object, name, packed: name.packedASCII, value, origin: origin)
    }

    /// Adds a data property without consulting the prototype chain.
    @inline(never)
    private func createOrdinaryData(
        _ object: JSObject,
        _ key: JSPropertyKey,
        _ value: JSValue,
        origin: JSKeyOrigin
    ) -> Bool {
        guard case .string(let name) = key else { return false }
        let packed = name.packedASCII
        guard object.canAppendData(name, packed) else { return false }
        object.appendData(name, value, origin: origin)
        return true
    }

    func set(
        _ object: JSObject,
        _ key: JSPropertyKey,
        _ value: JSValue,
        receiver: JSValue,
        origin: JSKeyOrigin = .fixed
    ) throws -> Bool {
        if assignOrdinaryData(object, key, value, receiver: receiver, origin: origin) { return true }
        if let integerIndex = integerIndexedProperty(object, key), let view = object.typedArray {
            if case .object(let target) = receiver, target === object {
                let converted = try view.elementKind.convert(value, in: self)
                if case .index(let index) = integerIndex { try view.setElement(at: index, to: converted) }
                return true
            }
            guard case .index(let index) = integerIndex, !view.isOutOfBounds, index < view.length else {
                return true
            }
        }
        // A host setter takes precedence over inherited setters only
        // when invoked on its own receiver.
        if let operations = object.hostOperations, case .object(let target) = receiver,
            target === object, let setter = operations.setter(for: key)
        {
            return try setHostProperty(setter, value)
        }
        var current: JSObject? = object
        search: while let holder = current {
            if let proxy = holder.proxy { return try set(proxy: proxy, key, value, receiver: receiver) }
            // An inherited typed array absorbs writes to numeric names outside its elements.
            if holder !== object, let view = holder.typedArray,
                let integerIndex = integerIndexedProperty(holder, key)
            {
                guard case .index(let index) = integerIndex, !view.isOutOfBounds, index < view.length else {
                    return true
                }
            }
            if let property = holder.ownProperty(key) {
                switch property.slot {
                case .accessor(_, let setter):
                    guard let setter else { return false }
                    try callSetter(setter, receiver: receiver, value)
                    return true
                case .host(let accessor):
                    guard let setter = accessor.setter else { return false }
                    setter(value)
                    return true
                case .data:
                    guard property.writable else { return false }
                    break search
                }
            }
            current = prototype(of: holder)
        }
        guard case .object(let target) = receiver else { return false }
        if let existing = try getOwnProperty(target, key) {
            guard case .data = existing.slot, existing.writable else { return false }
            return try defineOwnProperty(target, key, JSPropertyDescriptor(value: value))
        }
        return try defineOwnProperty(target, key, .data(value), origin: origin)
    }

    /// Assigns a property and applies the strict mode rule for rejected assignments.
    func put(_ base: JSValue, _ key: String, _ value: JSValue) throws {
        try put(base, JSPropertyKey.string(key), value)
    }

    func put(
        _ base: JSValue,
        _ key: JSPropertyKey,
        _ value: JSValue,
        origin: JSKeyOrigin = .fixed
    ) throws {
        let accepted: Bool
        switch base {
        case .object(let object): accepted = try set(object, key, value, receiver: base, origin: origin)
        case .undefined, .null: throw JSError.type("cannot set property '\(key)' of \(base.description)")
        default: accepted = try set(try toObject(base), key, value, receiver: base, origin: origin)
        }
        if !accepted, strict { throw JSError.type("cannot assign to read-only property '\(key)'") }
    }

    func deleteProperty(_ object: JSObject, _ key: String) throws -> Bool {
        try deleteProperty(object, JSPropertyKey.string(key))
    }

    func deleteProperty(_ object: JSObject, _ key: JSPropertyKey) throws -> Bool {
        if let deleted = object.deleteOwn(key) { return deleted }
        if let integerIndex = integerIndexedProperty(object, key), let view = object.typedArray {
            guard case .index(let index) = integerIndex else { return true }
            return view.isOutOfBounds || index >= view.length
        }
        if let proxy = object.proxy { return try deleteProperty(proxy: proxy, key) }
        guard let property = object.ownProperty(key) else { return true }
        guard property.configurable else { return false }
        if let operations = object.hostOperations, case .string(let name) = key {
            switch operations {
            case .named(_, let remove):
                remove(name.text)
                return true
            case .indexed:
                if JSObject.arrayIndex(name) != nil { return false }
            }
        }
        object.removeOwn(key)
        return true
    }

    private func setHostProperty(_ setter: (JSValue) throws -> Void, _ value: JSValue) throws -> Bool {
        _ = try callHost(
            { _ in
                try setter(value)
                return .undefined
            },
            arguments: []
        )
        return true
    }

    /// `[[DefineOwnProperty]]` for ordinary objects and arrays.
    func defineOwnProperty(_ object: JSObject, _ key: String, _ descriptor: JSPropertyDescriptor) throws
        -> Bool
    {
        try defineOwnProperty(object, JSPropertyKey.string(key), descriptor)
    }

    /// `CompletePropertyDescriptor`, as a stored property.
    static func completePropertyDescriptor(_ descriptor: JSPropertyDescriptor) -> JSProperty {
        var property: JSProperty
        if descriptor.isAccessor {
            property = JSProperty(
                slot: .accessor(getter: descriptor.getter, setter: descriptor.setter),
                writable: false
            )
        } else {
            property = JSProperty(
                slot: .data(descriptor.value ?? .undefined),
                writable: descriptor.writable ?? false
            )
        }
        property.enumerable = descriptor.enumerable ?? false
        property.configurable = descriptor.configurable ?? false
        return property
    }

    /// `IsCompatiblePropertyDescriptor`.
    func isCompatiblePropertyDescriptor(
        _ descriptor: JSPropertyDescriptor,
        with current: JSProperty?,
        extensible: Bool
    ) -> Bool {
        guard let current else { return extensible }
        if current.configurable { return true }
        if descriptor.configurable == true { return false }
        if let enumerable = descriptor.enumerable, enumerable != current.enumerable { return false }
        guard descriptor.isAccessor || descriptor.isData else { return true }
        switch current.slot {
        case .accessor(let getter, let setter):
            guard descriptor.isAccessor else { return false }
            if descriptor.hasGetter, descriptor.getter !== getter { return false }
            if descriptor.hasSetter, descriptor.setter !== setter { return false }
        case .data(let value):
            guard !descriptor.isAccessor else { return false }
            if current.writable { return true }
            if descriptor.writable == true { return false }
            if let proposed = descriptor.value, !JSInterpreter.sameValue(proposed, value) { return false }
        case .host(let accessor):
            guard !descriptor.isAccessor else { return false }
            if current.writable { return true }
            if descriptor.writable == true { return false }
            if let proposed = descriptor.value,
                !JSInterpreter.sameValue(proposed, realm.adopt(accessor.getter()))
            {
                return false
            }
        }
        return true
    }

    func setFunctionName(_ function: JSObject, key: JSPropertyKey, prefix: String = "") {
        let name = JSString(prefix.isEmpty ? key.functionName : prefix + key.functionName)
        if function.overrideLazyFunctionName(name) { return }
        function.defineOwn(
            "name",
            JSProperty(
                slot: .data(.string(name)),
                writable: false,
                enumerable: false
            )
        )
    }

    func defineAccessor(
        _ function: JSObject,
        on target: JSObject,
        key: JSPropertyKey,
        isGetter: Bool,
        enumerable: Bool
    ) {
        var getter: JSObject?
        var setter: JSObject?
        if target.kind == .ordinary, !target.isProxy, target.hostProperties == nil {
            if let index = target.shape.index(of: JSShapeKey(key)) {
                let stored = target.shape.property(at: index)
                if stored.attributes.contains(.accessor) {
                    if case .object(let existingGetter) = target.cachedValue(at: stored.slot) {
                        getter = existingGetter
                    }
                    if case .object(let existingSetter) = target.cachedValue(at: stored.slot + 1) {
                        setter = existingSetter
                    }
                }
            }
        } else if case .accessor(let existingGetter, let existingSetter) = target.ownProperty(key)?.slot {
            (getter, setter) = (existingGetter, existingSetter)
        }
        if isGetter { getter = function } else { setter = function }
        target.defineOwn(
            key,
            JSProperty(
                slot: .accessor(getter: getter, setter: setter),
                writable: false,
                enumerable: enumerable
            )
        )
    }

    func defineOwnProperty(
        _ object: JSObject,
        _ key: JSPropertyKey,
        _ descriptor: JSPropertyDescriptor,
        origin: JSKeyOrigin = .fixed
    ) throws -> Bool {
        if let proxy = object.proxy { return try defineOwnProperty(proxy: proxy, key, descriptor) }
        if let integerIndex = integerIndexedProperty(object, key), let view = object.typedArray {
            guard case .index(let index) = integerIndex else { return false }
            guard !view.isOutOfBounds, index < view.length else { return false }
            guard !descriptor.isAccessor, descriptor.configurable != false, descriptor.enumerable != false,
                descriptor.writable != false
            else { return false }
            guard let value = descriptor.value else { return true }
            return try typedArraySet(object, index: index, value: value)
        }
        if case .indexed(nil) = object.hostOperations, case .string(let name) = key,
            JSObject.arrayIndex(name) != nil
        {
            return false
        }
        if let setter = object.hostOperations?.setter(for: key) {
            guard descriptor.isData else { return false }
            return try setHostProperty(setter, descriptor.value ?? .undefined)
        }
        if object.kind == .array, case .string(let name) = key {
            if name == "length" { return try defineArrayLength(object, descriptor) }
            if let index = JSObject.arrayIndex(name), index >= object.arrayLength, !object.lengthWritable {
                return false
            }
        }
        guard let current = object.ownProperty(key) else {
            guard object.extensible else { return false }
            object.defineOwn(key, Self.completePropertyDescriptor(descriptor), origin: origin)
            return true
        }

        guard isCompatiblePropertyDescriptor(descriptor, with: current, extensible: object.extensible) else {
            return false
        }

        var currentGetter: JSObject?
        var currentSetter: JSObject?
        if case .accessor(let getter, let setter) = current.slot {
            (currentGetter, currentSetter) = (getter, setter)
        }
        let currentIsAccessor = current.isAccessor

        var updated = current
        if descriptor.isAccessor {
            updated.slot = .accessor(
                getter: descriptor.hasGetter ? descriptor.getter : currentGetter,
                setter: descriptor.hasSetter ? descriptor.setter : currentSetter
            )
            updated.writable = false
        } else if descriptor.isData, currentIsAccessor {
            updated.slot = .data(descriptor.value ?? .undefined)
            updated.writable = descriptor.writable ?? false
        } else if !currentIsAccessor {
            if let value = descriptor.value { updated.slot = .data(value) }
            if let writable = descriptor.writable { updated.writable = writable }
        }
        if let enumerable = descriptor.enumerable { updated.enumerable = enumerable }
        if let configurable = descriptor.configurable { updated.configurable = configurable }

        // The characters and length of a String object are fixed and are not stored.
        if object.kind == .string, object.storedProperty(key) == nil { return true }
        object.defineOwn(key, updated)
        return true
    }

    private func defineArrayLength(_ array: JSObject, _ descriptor: JSPropertyDescriptor) throws -> Bool {
        var newLength = array.arrayLength
        if let value = descriptor.value {
            // The value is converted twice, as `ArraySetLength` specifies.
            let length = try toUint32(value)
            let number = try toNumber(value)
            guard Double(length) == number else { throw JSError.range("invalid array length") }
            newLength = Int(length)
        }
        if descriptor.isAccessor || descriptor.configurable == true || descriptor.enumerable == true {
            return false
        }
        if !array.lengthWritable {
            return descriptor.writable != true && newLength == array.arrayLength
        }
        let truncated = array.setArrayLength(newLength)
        if descriptor.writable == false { array.lengthWritable = false }
        return truncated
    }

    /// `CreateDataPropertyOrThrow`.
    func createDataProperty(_ object: JSObject, _ key: String, _ value: JSValue) throws {
        try createDataProperty(object, JSPropertyKey.string(key), value)
    }

    func createDataProperty(
        _ object: JSObject,
        _ key: JSPropertyKey,
        _ value: JSValue,
        origin: JSKeyOrigin = .fixed
    ) throws {
        if createOrdinaryData(object, key, value, origin: origin) { return }
        guard try defineOwnProperty(object, key, .data(value), origin: origin) else {
            throw JSError.type("cannot define property '\(key)'")
        }
    }

    // MARK: Type conversion

    @inline(__always)
    static func toBoolean(_ value: JSValue) -> Bool {
        switch value {
        case .undefined, .null: false
        case .boolean(let value): value
        case .number(let value): !value.isNaN && value != 0
        case .bigInt(let value): value != .zero
        case .string(let value): !value.isEmpty
        case .object(let object): !object.isHTMLDDA
        case .symbol: true
        }
    }

    private static let hintString = JSString("string")
    private static let hintNumber = JSString("number")
    private static let hintDefault = JSString("default")

    func toPrimitive(_ value: JSValue, hint: JSPrimitiveHint = .none) throws -> JSValue {
        guard case .object(let object) = value else { return value }
        return try toPrimitive(object, hint: hint)
    }

    @inline(__always)
    func toPrimitive(_ object: JSObject, hint: JSPrimitiveHint = .none) throws -> JSValue {
        let found = lookupSymbolSlot(object, symbols.toPrimitive)
        let exotic: JSValue
        switch found.kind {
        case .absent: return try ordinaryToPrimitive(object, hint: hint)
        case .data:
            let storage = found.holder.unsafelyUnwrapped._withUnsafeGuaranteedRef {
                $0.cachedStorage(at: found.slot)
            }
            if let fn = storage.unretainedObject,
                let code = fn._withUnsafeGuaranteedRef({ $0.enteredCode }),
                let constant = code._withUnsafeGuaranteedRef({ Self.constantReturnValue(of: $0) })
            {
                try charge(code._withUnsafeGuaranteedRef { $0.entrySteps })
                if case .object = constant {
                    throw JSError.type("cannot convert an object to a primitive value")
                }
                return constant
            }
            exotic = storage.pointee
        case .getter:
            let getter = found.holder.unsafelyUnwrapped._withUnsafeGuaranteedRef {
                $0.cachedValue(at: found.slot)
            }
            if case .object(let fn) = getter {
                exotic = try callAccessor(fn, receiver: .object(object))
            } else {
                exotic = .undefined
            }
        case .undecided:
            exotic = try get(
                found.holder.unsafelyUnwrapped.takeUnretainedValue(),
                .symbol(symbols.toPrimitive),
                receiver: .object(object)
            )
        }
        if !JSInterpreter.isNullish(exotic) {
            guard JSInterpreter.isCallable(exotic) else {
                throw JSError.type("Symbol.toPrimitive is not a function")
            }
            let name =
                hint == .string
                ? Self.hintString : hint == .number ? Self.hintNumber : Self.hintDefault
            let result = try callBack(exotic, this: .object(object), count: 1) { _ in .string(name) }
            if case .object = result { throw JSError.type("cannot convert an object to a primitive value") }
            return result
        }
        return try ordinaryToPrimitive(object, hint: hint)
    }

    func ordinaryToPrimitive(_ object: JSObject, hint: JSPrimitiveHint) throws -> JSValue {
        for name in hint == .string ? ["toString", "valueOf"] : ["valueOf", "toString"] {
            let method = try get(object, name)
            guard JSInterpreter.isCallable(method) else { continue }
            let result = try callBack(method, this: .object(object), count: 0) { _ in .undefined }
            if case .object = result { continue }
            return result
        }
        throw JSError.type("cannot convert an object to a primitive value")
    }

    func toNumber(_ value: JSValue) throws -> Double {
        switch value {
        case .undefined: return .nan
        case .null: return 0
        case .boolean(let value): return value ? 1 : 0
        case .number(let value): return value
        case .string(let value): return value.withUTF8(JSNumber.parse)
        case .object: return try toNumber(try toPrimitive(value, hint: .number))
        case .symbol: throw JSError.type("cannot convert a Symbol to a number")
        case .bigInt: throw JSError.type("cannot implicitly convert a BigInt to a number")
        }
    }

    func toNumeric(_ value: JSValue) throws -> JSValue {
        let primitive = try toPrimitive(value, hint: .number)
        if case .bigInt = primitive { return primitive }
        return .number(try toNumber(primitive))
    }

    func toString(_ value: JSValue) throws -> String {
        try toJSString(value).text
    }

    func toJSString(_ value: JSValue) throws -> JSString {
        switch value {
        case .bigInt(let integer): return try bigIntString(integer)
        case .string(let value): return value
        case .object: return try toJSString(try toPrimitive(value, hint: .string))
        case .symbol: throw JSError.type("cannot convert a Symbol to a string")
        case .number(let number): return JSNumber.text(from: number)
        default: return JSString(value.description)
        }
    }

    func toPropertyKey(_ value: JSValue) throws -> JSPropertyKey {
        switch value {
        case .string(let value): return .string(value)
        case .symbol(let symbol): return .symbol(symbol)
        case .number(let value):
            // Small non-negative integers are the common case for element access.
            if value >= 0, value < 1e15, value.rounded(.down) == value,
                let packed = PackedASCII.integer(Int(value))
            {
                return .string(JSString.unpackPackedASCII(packed))
            }
            return .string(JSNumber.text(from: value))
        case .object:
            let primitive = try toPrimitive(value, hint: .string)
            if case .symbol(let symbol) = primitive { return .symbol(symbol) }
            return .string(try toJSString(primitive))
        default: return .string(try toJSString(value))
        }
    }

    func toObject(_ value: JSValue) throws -> JSObject {
        switch value {
        case .object(let object): return object
        case .undefined, .null: throw JSError.type("cannot convert \(value.description) to an object")
        case .boolean: return makeWrapper(value, prototype: booleanPrototype, kind: .boolean)
        case .number: return makeWrapper(value, prototype: numberPrototype, kind: .number)
        case .bigInt: return makeWrapper(value, prototype: bigIntPrototype, kind: .bigInt)
        case .string: return makeWrapper(value, prototype: stringPrototype, kind: .string)
        case .symbol: return makeWrapper(value, prototype: symbolPrototype, kind: .symbol)
        }
    }

    func makeWrapper(_ value: JSValue, prototype: JSObject, kind: JSObject.Kind) -> JSObject {
        let wrapper = makeObject(prototype: prototype, kind: kind)
        wrapper.primitive = value
        return wrapper
    }

    /// `toNumber` without a call for a number, which most arguments are.
    @inline(__always)
    private func toNumberInPlace(_ value: JSValue) throws -> Double {
        if case .number(let number) = value { return number }
        return try toNumber(value)
    }

    func toInt32(_ value: JSValue) throws -> Int32 { JSNumber.toInt32(try toNumberInPlace(value)) }
    func toUint32(_ value: JSValue) throws -> UInt32 { JSNumber.toUint32(try toNumberInPlace(value)) }

    func toIntegerOrInfinity(_ value: JSValue) throws -> Double {
        JSNumber.toIntegerOrInfinity(try toNumberInPlace(value))
    }

    /// `ToLength`, clamped to 2^53 - 1.
    func toLength(_ value: JSValue) throws -> Double {
        min(max(try toIntegerOrInfinity(value), 0), 9_007_199_254_740_991)
    }

    func lengthOfArrayLike(_ object: JSObject) throws -> Double {
        if object.kind == .array { return Double(object.arrayLength) }
        if !object.isProxy, object.kind == .ordinary || object.kind == .arguments,
            let value = object.storedData(packed: .length)
        {
            return try toLength(value)
        }
        return try toLength(try get(object, "length"))
    }

    /// Reads an indexed array-like element without building a property name
    /// when the object stores a dense element or own data property. Nil asks
    /// the ordinary property path to decide.
    @inline(__always)
    func fastArrayLikeElement(_ object: JSObject, index: Int) throws -> JSValue? {
        guard !object.isProxy else { return nil }
        switch object.kind {
        case .array:
            return index < object.elements.count ? object.elements[index] : nil
        case .arguments:
            if let name = object.mappedParameters[index] {
                return object.parameterScope?.bindings[name]?.value
            }
            if let packed = PackedASCII.integer(index),
                let value = object.storedData(packed: packed)
            {
                return value
            }
            return nil
        case .ordinary:
            if let packed = PackedASCII.integer(index),
                let value = object.storedData(packed: packed)
            {
                return value
            }
            return nil
        case .typedArray:
            // A shrunk buffer leaves its views with absent elements.
            return try object.typedArray?.element(at: index)
        default:
            return nil
        }
    }

    /// Resolves a relative index argument, such as the bounds given to `slice`, against `length`.
    func relativeIndex(_ value: JSValue, length: Double, fallback: Double) throws -> Double {
        if case .undefined = value { return fallback }
        let relative = try toIntegerOrInfinity(value)
        return relative < 0 ? max(length + relative, 0) : min(relative, length)
    }

    @inline(__always)
    static func isCallable(_ value: JSValue) -> Bool {
        if case .object(let object) = value { return object.isCallable }
        return false
    }

    static func isConstructor(_ object: JSObject) -> Bool {
        var object = object
        // A chain of bound functions can have more links than the stack has room for.
        while true {
            guard let function = object.asFunction else { return object.constructsProxy }
            if let node = function.node { return node.kind != .normal || node.isOrdinaryConstructor }
            switch function.native?.callee {
            case .builtin(let constructs, _): return constructs
            case .bound(let target, _): object = target
            case .host: return true
            case .released, nil: return false
            }
        }
    }

    static func typeName(of value: JSValue) -> String {
        switch value {
        case .undefined: "undefined"
        case .null: "object"
        case .boolean: "boolean"
        case .number: "number"
        case .bigInt: "bigint"
        case .string: "string"
        case .symbol: "symbol"
        case .object(let object):
            !object.isCallable ? "object" : object.isHTMLDDA ? "undefined" : "function"
        }
    }

    // MARK: Comparison

    @inline(__always)
    static func isStrictlyEqual(_ left: JSValue, _ right: JSValue) -> Bool {
        switch (left, right) {
        case (.undefined, .undefined), (.null, .null): return true
        case (.boolean(let a), .boolean(let b)): return a == b
        case (.number(let a), .number(let b)): return a == b
        case (.bigInt(let a), .bigInt(let b)): return a == b
        case (.string(let a), .string(let b)): return a == b
        case (.object(let a), .object(let b)): return a === b
        case (.symbol(let a), .symbol(let b)): return a === b
        default: return false
        }
    }

    static func sameValueZero(_ left: JSValue, _ right: JSValue) -> Bool {
        if case (.number(let a), .number(let b)) = (left, right), a.isNaN, b.isNaN { return true }
        return isStrictlyEqual(left, right)
    }

    static func sameValue(_ left: JSValue, _ right: JSValue) -> Bool {
        if case (.number(let a), .number(let b)) = (left, right) {
            if a.isNaN && b.isNaN { return true }
            if a == 0 && b == 0 { return a.sign == b.sign }
        }
        return isStrictlyEqual(left, right)
    }

    func isLooselyEqual(_ left: JSValue, _ right: JSValue) throws -> Bool {
        switch (left, right) {
        case (.undefined, .null), (.null, .undefined): return true
        case (.number, .string), (.string, .number): return try toNumber(left) == toNumber(right)
        case (.bigInt(let n), .string(let text)), (.string(let text), .bigInt(let n)):
            return try stringToBigInt(text) == .integer(n)
        case (.bigInt(let n), .number(let x)), (.number(let x), .bigInt(let n)):
            return (try? JSBigInt(x)) == n
        case (.boolean, _): return try isLooselyEqual(.number(try toNumber(left)), right)
        case (_, .boolean): return try isLooselyEqual(left, .number(try toNumber(right)))
        case (.object, .number), (.object, .bigInt), (.object, .string), (.object, .symbol):
            return try isLooselyEqual(try toPrimitive(left), right)
        case (.number, .object), (.bigInt, .object), (.string, .object), (.symbol, .object):
            return try isLooselyEqual(left, try toPrimitive(right))
        case (.object(let object), .undefined), (.object(let object), .null),
            (.undefined, .object(let object)), (.null, .object(let object)):
            return object.isHTMLDDA
        default: return JSInterpreter.isStrictlyEqual(left, right)
        }
    }

    /// `IsLessThan` on primitive values. NaN and malformed integer strings are unordered.
    /// For mixed numerics, round the Number toward the appropriate integer boundary
    /// to preserve strict ordering without ever rounding the BigInt.
    func isLessThan(_ left: JSValue, _ right: JSValue) throws -> Bool? {
        switch (left, right) {
        case (.string(let a), .string(let b)): return a.precedes(b)
        case (.bigInt(let a), .bigInt(let b)): return a < b
        case (.bigInt(let a), .string(let text)):
            return try stringToBigInt(text).map { .integer(a) < $0 }
        case (.string(let text), .bigInt(let b)):
            return try stringToBigInt(text).map { $0 < .integer(b) }
        case (.bigInt(let a), _):
            let b = try toNumber(right)
            if b.isNaN { return nil }
            if b.isInfinite { return b > 0 }
            return try a < JSBigInt(b.rounded(.up))
        case (_, .bigInt(let b)):
            let a = try toNumber(left)
            if a.isNaN { return nil }
            if a.isInfinite { return a < 0 }
            return try JSBigInt(a.rounded(.down)) < b
        default: break
        }
        let a = try toNumber(left)
        let b = try toNumber(right)
        if a.isNaN || b.isNaN { return nil }
        return a < b
    }

    func instanceOf(_ value: JSValue, _ target: JSValue) throws -> Bool {
        guard case .object(let constructor) = target else {
            throw JSError.type("the right-hand side of 'instanceof' is not an object")
        }
        let method = try get(constructor, .symbol(symbols.hasInstance))
        if !JSInterpreter.isNullish(method) {
            return JSInterpreter.toBoolean(try call(method, this: target, [value]))
        }
        guard constructor.isCallable else {
            throw JSError.type("the right-hand side of 'instanceof' is not callable")
        }
        return try ordinaryHasInstance(constructor, value)
    }

    func ordinaryHasInstance(_ constructor: JSObject, _ value: JSValue) throws -> Bool {
        guard constructor.isCallable else { return false }
        if case .bound(let target, _)? = constructor.asFunction?.native?.callee {
            return try instanceOf(value, .object(target))
        }
        guard case .object(let object) = value else { return false }
        guard case .object(let expected) = try get(constructor, "prototype") else {
            throw JSError.type("the 'prototype' of the right-hand side of 'instanceof' is not an object")
        }
        var current = try getPrototypeOf(object)
        while let candidate = current {
            try step()
            if candidate === expected { return true }
            current = try getPrototypeOf(candidate)
        }
        return false
    }

    // MARK: Operators

    func concatenate(_ left: JSString, _ right: JSString) throws -> JSValue {
        guard left.byteCount <= Self.maximumMaterializedBytes - right.byteCount else {
            throw JSError.range("invalid string length")
        }
        return .string(left + right)
    }

    func applyBinary(_ operation: JSBinaryOperator, _ left: JSValue, _ right: JSValue) throws -> JSValue {
        if case .number(let x) = left, case .number(let y) = right {
            switch operation {
            case .add: return .number(x + y)
            case .subtract: return .number(x - y)
            case .multiply: return .number(x * y)
            case .divide: return .number(x / y)
            case .remainder: return .number(x.truncatingRemainder(dividingBy: y))
            case .power: return .number(JSNumber.power(x, y))
            case .bitwiseAnd: return .number(Double(JSNumber.toInt32(x) & JSNumber.toInt32(y)))
            case .bitwiseOr: return .number(Double(JSNumber.toInt32(x) | JSNumber.toInt32(y)))
            case .bitwiseXor: return .number(Double(JSNumber.toInt32(x) ^ JSNumber.toInt32(y)))
            case .leftShift: return .number(Double(JSNumber.toInt32(x) << (JSNumber.toUint32(y) & 31)))
            case .rightShift: return .number(Double(JSNumber.toInt32(x) >> (JSNumber.toUint32(y) & 31)))
            case .unsignedRightShift:
                return .number(Double(JSNumber.toUint32(x) >> (JSNumber.toUint32(y) & 31)))
            case .lessThan: return .boolean(x < y)
            case .greaterThan: return .boolean(x > y)
            case .lessThanOrEqual: return .boolean(x <= y)
            case .greaterThanOrEqual: return .boolean(x >= y)
            case .looselyEqual, .strictlyEqual: return .boolean(x == y)
            case .looselyNotEqual, .strictlyNotEqual: return .boolean(x != y)
            default: break
            }
        }
        if case .bigInt(let x) = left, case .bigInt(let y) = right {
            switch operation {
            case .lessThan: return .boolean(x < y)
            case .greaterThan: return .boolean(y < x)
            case .lessThanOrEqual: return .boolean(!(y < x))
            case .greaterThanOrEqual: return .boolean(!(x < y))
            case .add, .subtract, .multiply, .divide, .remainder, .bitwiseAnd, .bitwiseOr, .bitwiseXor,
                .leftShift, .rightShift:
                return .bigInt(try applyBigInt(operation, x, y))
            default: break
            }
        }
        switch operation {
        case .add:
            if case .string(let text) = left, case .number(let number) = right {
                return try concatenate(text, JSNumber.text(from: number))
            }
            if case .number(let number) = left, case .string(let text) = right {
                return try concatenate(JSNumber.text(from: number), text)
            }
            let a = try toPrimitive(left)
            let b = try toPrimitive(right)
            if case .string(let text) = a { return try concatenate(text, try toJSString(b)) }
            if case .string(let text) = b { return try concatenate(try toJSString(a), text) }
            return try applyNumeric(operation, a, b)
        case .looselyEqual: return .boolean(try isLooselyEqual(left, right))
        case .looselyNotEqual: return .boolean(!(try isLooselyEqual(left, right)))
        case .strictlyEqual: return .boolean(JSInterpreter.isStrictlyEqual(left, right))
        case .strictlyNotEqual: return .boolean(!JSInterpreter.isStrictlyEqual(left, right))
        case .lessThan, .greaterThan, .lessThanOrEqual, .greaterThanOrEqual:
            let a = try toPrimitive(left, hint: .number)
            let b = try toPrimitive(right, hint: .number)
            switch operation {
            case .lessThan: return .boolean(try isLessThan(a, b) ?? false)
            case .greaterThan: return .boolean(try isLessThan(b, a) ?? false)
            case .lessThanOrEqual: return .boolean(try isLessThan(b, a).map { !$0 } ?? false)
            default: return .boolean(try isLessThan(a, b).map { !$0 } ?? false)
            }
        case .instanceOf: return .boolean(try instanceOf(left, right))
        case .inOperator:
            guard case .object(let object) = right else {
                throw JSError.type("the right-hand side of 'in' is not an object")
            }
            return .boolean(try hasProperty(object, try toPropertyKey(left)))
        default: return try applyNumeric(operation, left, right)
        }
    }

    private func applyNumeric(_ operation: JSBinaryOperator, _ left: JSValue, _ right: JSValue) throws
        -> JSValue
    {
        let a: JSValue
        if case .number = left { a = left } else { a = try toNumeric(left) }
        let b: JSValue
        if case .number = right { b = right } else { b = try toNumeric(right) }
        if case .bigInt(let x) = a, case .bigInt(let y) = b {
            return .bigInt(try applyBigInt(operation, x, y))
        }
        guard case .number(let x) = a, case .number(let y) = b else {
            throw JSError.type("cannot mix BigInt and Number")
        }
        switch operation {
        case .add: return .number(x + y)
        case .subtract: return .number(x - y)
        case .multiply: return .number(x * y)
        case .divide: return .number(x / y)
        case .remainder: return .number(x.truncatingRemainder(dividingBy: y))
        case .power: return .number(JSNumber.power(x, y))
        case .bitwiseAnd: return .number(Double(JSNumber.toInt32(x) & JSNumber.toInt32(y)))
        case .bitwiseOr: return .number(Double(JSNumber.toInt32(x) | JSNumber.toInt32(y)))
        case .bitwiseXor: return .number(Double(JSNumber.toInt32(x) ^ JSNumber.toInt32(y)))
        case .leftShift: return .number(Double(JSNumber.toInt32(x) << (JSNumber.toUint32(y) & 31)))
        case .rightShift: return .number(Double(JSNumber.toInt32(x) >> (JSNumber.toUint32(y) & 31)))
        case .unsignedRightShift:
            return .number(Double(JSNumber.toUint32(x) >> (JSNumber.toUint32(y) & 31)))
        default: throw JSError.syntax("unsupported binary operator '\(operation.rawValue)'")
        }
    }

    // MARK: Calls

    func call(_ function: JSValue, this: JSValue, _ arguments: [JSValue]) throws -> JSValue {
        if case .object(let object) = function, let code = object.enteredCode {
            return try code._withUnsafeGuaranteedRef {
                try run($0, object, this: this, arguments, newTarget: nil)
            }
        }
        try checkStack()
        guard case .object(let object) = function else {
            throw JSError.type("value is not a function")
        }
        if let code = object.scriptFunction {
            let node = code.node.takeUnretainedValue()
            guard node.kind == .normal else {
                throw JSError.type("a class constructor cannot be invoked without 'new'")
            }
            return try callUser(
                node,
                closure: code.closure.takeUnretainedValue(),
                function: object,
                this: this,
                arguments
            )
        }
        if let native = object.asFunction?.native {
            return try callNative(native, this: this, arguments)
        }
        guard object.isCallable, let proxy = object.proxy else {
            throw JSError.type("value is not a function")
        }
        return try call(proxy: proxy, this: this, arguments)
    }

    private func callNative(_ native: JSNativeFunction, this: JSValue, _ arguments: [JSValue]) throws
        -> JSValue
    {
        if let body = native.body {
            return try arguments.withUnsafeBufferPointer { try body(self, this, $0, nil) }
        }
        switch native.callee {
        case .host(let name):
            guard let body = hostFunctions[name] else {
                throw JSError.reference("host function '\(name)' is unavailable")
            }
            return try callHost(body, arguments: arguments)
        case .bound(let target, let boundThis):
            return try call(.object(target), this: boundThis, native.boundArguments + arguments)
        case .builtin, .released: throw JSError.type("value is not a function")
        }
    }

    private func hostExceptionValue(_ exception: JSHostException) -> JSValue {
        if let makeHostException { return .object(makeHostException(self, exception)) }
        let error = makeError("Error", exception.message)
        error.defineOwn("name", .hidden(.string(exception.name)))
        return .object(error)
    }

    @inline(__always)
    func callHost(_ body: ([JSValue]) throws -> JSValue, arguments: [JSValue]) throws -> JSValue {
        do {
            return realm.adopt(try body(arguments))
        } catch let exception as JSHostException {
            throw JSThrow(value: hostExceptionValue(exception))
        } catch {
            if error is JSError || error is JSThrow { throw error }
            throw JSError.host(String(describing: error))
        }
    }

    @inline(__always)
    func callHost(
        _ body: ([JSValue]) throws -> JSValue,
        arguments: UnsafeBufferPointer<JSValue>
    ) throws -> JSValue {
        try callHost(body, arguments: arguments.isEmpty ? [] : Array(arguments))
    }

    func construct(_ constructor: JSObject, _ arguments: [JSValue], newTarget: JSObject? = nil) throws
        -> JSValue
    {
        try checkStack()
        let target = newTarget ?? constructor
        if constructor.constructsProxy, let proxy = constructor.proxy {
            return try construct(proxy: proxy, arguments, newTarget: target)
        }
        guard let function = constructor.asFunction else {
            throw JSError.type("value is not a constructor")
        }
        if let node = function.node, let closure = function.closure {
            guard JSInterpreter.isConstructor(constructor) else {
                throw JSError.type("value is not a constructor")
            }
            if node.kind == .derivedConstructor {
                if node.isDefaultConstructor {
                    // The default derived constructor forwards its arguments without iterating them.
                    guard let parent = self.prototype(of: constructor), JSInterpreter.isConstructor(parent)
                    else { throw JSError.type("the superclass is not a constructor") }
                    guard callDepth < limits.maximumCallDepth else {
                        throw JSError.range("maximumCallDepth reached")
                    }
                    callDepth += 1
                    defer { callDepth -= 1 }
                    let result = try construct(parent, arguments, newTarget: target)
                    if case .object(let object) = result { try initializeInstance(object, of: constructor) }
                    if target === constructor, case .object(let object) = result { node.noteInstance(object) }
                    return result
                }
                if !closure.hasWith, let code = try compiledCode(for: node) {
                    let flags = JSFrame.Flags.constructs.union(.isDerived)
                    return try run(
                        code,
                        constructor,
                        this: .undefined,
                        arguments,
                        newTarget: target,
                        flags: target === constructor ? flags.union(.isNewTarget) : flags
                    )
                }
                let (result, scope) = try runUserWithScope(
                    node,
                    closure: closure,
                    function: constructor,
                    this: nil,
                    arguments,
                    newTarget: target
                )
                if case .object = result { return result }
                guard case .undefined = result else {
                    throw JSError.type("a derived constructor may only return an object or undefined")
                }
                guard let this = scope.thisValue else {
                    throw JSError.reference("'super' must be called before a derived constructor returns")
                }
                if target === constructor, case .object(let object) = this { node.noteInstance(object) }
                return this
            }
            // An ordinary constructor has a non-configurable data prototype.
            // When it always replaces its unused receiver, neither the receiver
            // nor a still-lazy prototype needs to be materialized. Reflect can
            // supply an alternate newTarget whose prototype read is observable.
            if target === constructor, constructor.classElements == nil, node.returnsObjectWithoutReceiver {
                return try runUser(
                    node,
                    closure: closure,
                    function: constructor,
                    this: .undefined,
                    arguments,
                    newTarget: target
                )
            }
            let object = makeObject(prototype: try self.prototype(forNew: target, default: objectPrototype))
            object.reserveSlots(target.instanceSlots)
            try initializeInstance(object, of: constructor)
            let result = try runUser(
                node,
                closure: closure,
                function: constructor,
                this: .object(object),
                arguments,
                newTarget: target
            )
            if case .object = result { return result }
            if target === constructor { node.noteInstance(object) }
            return .object(object)
        }
        guard let native = function.native else { throw JSError.type("value is not a constructor") }
        switch native.callee {
        case .builtin(constructs: true, _):
            guard let body = native.body else { break }
            return try arguments.withUnsafeBufferPointer { try body(self, .undefined, $0, target) }
        case .bound(let boundTarget, _):
            // The end of the chain decides whether it can construct. Asking at every link would take
            // quadratic time.
            return try construct(
                boundTarget,
                native.boundArguments + arguments,
                newTarget: target === constructor ? boundTarget : target
            )
        case .host: return try callNative(native, this: .undefined, arguments)
        case .builtin, .released: break
        }
        throw JSError.type("value is not a constructor")
    }

    /// The prototype for an object created by an intrinsic constructor.
    func prototype(forNew newTarget: JSObject?, default fallback: JSObject) throws -> JSObject {
        guard let newTarget else { return fallback }
        let prototype = try getNamed(
            newTarget,
            "prototype",
            packed: .prototype,
            receiver: .object(newTarget)
        )
        if case .object(let prototype) = prototype { return prototype }
        return try defaultPrototype(fallback, realmOf: newTarget)
    }

    /// GetFunctionRealm follows bound functions and proxies without another
    /// observable property read. Only host views cross interpreter boundaries.
    private func defaultPrototype(_ fallback: JSObject, realmOf constructor: JSObject) throws -> JSObject {
        var function = constructor
        var owner = self
        var views: [JSRealmView] = []
        while true {
            if let proxy = function.proxy {
                guard let target = proxy.target else {
                    throw JSError.type("cannot construct with a revoked proxy")
                }
                if let view = proxy.realmView, let original = proxy.viewed {
                    owner = try view.access().interpreter
                    views.append(view)
                    function = original
                } else {
                    function = target
                }
            } else if case .bound(let target, _)? = function.asFunction?.native?.callee {
                function = target
            } else {
                break
            }
        }
        guard owner !== self,
            let name = intrinsicPrototypes.first(where: { $0.value === fallback })?.key
        else { return fallback }

        // The other realm need not have used this namespace yet. Run only
        // its pending installer, never a script-supplied getter.
        if case .host(let namespace, _) = name, owner.intrinsicPrototypes[name] == nil {
            _ = owner.globalObject.materializeLazyProperty(namespace)
        }
        guard let prototype = owner.intrinsicPrototypes[name] else { return fallback }

        // Reuse each realm's identity map, including for a chain of views
        // that passes through more than one frame.
        var value = JSValue.object(prototype)
        for view in views.reversed() { value = try view.toLocal(value) }
        guard case .object(let local) = value else { throw JSError.type("realm is no longer active") }
        return local
    }

    func functionPrototype(for node: JSFunctionNode) -> JSObject {
        if node.isGenerator {
            return node.isAsync ? asyncGeneratorFunctionPrototype : generatorFunctionPrototype
        }
        return node.isAsync ? asyncFunctionPrototype : functionPrototype
    }

    func makeFunction(_ node: JSFunctionNode, scope: JSScope) -> JSObject {
        var closure = scope
        if node.bindsOwnName { node.dropUnusedOwnName(stackLimit: executionState.pointee.stackLimit) }
        if node.bindsOwnName {
            closure = makeScope(parent: scope)
            setStaticLayout(closure, node.ownNameScopeLayout())
        }
        registerScope(closure)
        let function = JSFunction(
            node,
            closure: closure,
            prototype: functionPrototype(for: node),
            shapes: realm.shapes
        )
        realm.add(function)
        if let code = node.compiledRaw, !closure.hasWith {
            function.code = Unmanaged.fromOpaque(code)
        }
        if node.bindsOwnName, let name = node.name {
            node.ownNameScopeLayout().declareNames(in: closure) {
                closure.bindings[name] = JSScope.Binding(
                    value: .object(function),
                    mutable: false,
                    throwsOnAssignment: false
                )
            }
        }
        return function
    }

    func callUser(
        _ node: JSFunctionNode,
        closure: JSScope,
        function: JSObject,
        this: JSValue,
        _ arguments: [JSValue]
    ) throws -> JSValue {
        if node.isAsync && !node.isGenerator {
            if !closure.hasWith, let code = try compiledCode(for: node) {
                if let script = function.asFunction, script.code == nil {
                    script.code = Unmanaged.passUnretained(code)
                }
                return try run(code, function, this: this, arguments, newTarget: nil)
            }
            return .object(
                try startAsyncUser(node, closure: closure, function: function, this: this, arguments)
            )
        }
        return try runUser(node, closure: closure, function: function, this: this, arguments, newTarget: nil)
    }

    /// Async functions allocate their Promise before evaluating their body. The
    /// body scope survives its suspended jobs, while native call depth only
    /// covers the synchronous prefix that creates that scope.
    private func startAsyncUser(
        _ node: JSFunctionNode,
        closure: JSScope,
        function: JSObject,
        this: JSValue,
        _ arguments: [JSValue]
    ) throws -> JSObject {
        try requireTree(of: node)
        let capability = newPromiseCapability()
        guard callDepth < limits.maximumCallDepth else {
            try rejectPromise(
                capability.promise,
                reason: .object(makeError("RangeError", "maximumCallDepth reached"))
            )
            return capability.promise
        }
        callDepth += 1
        sourceStack?.push(node.name ?? node.inferredName, ObjectIdentifier(node))
        let saved = beginCode(strict: node.strict, referrer: node.dynamicImportReferrer)
        defer {
            sourceStack?.pop()
            callDepth -= 1
            endCode(saved)
        }

        do {
            let environments = try prepareUser(
                node,
                closure: closure,
                function: function,
                this: this,
                arguments,
                newTarget: nil
            )
            try JSAsyncExecution(
                interpreter: self,
                statements: node.body,
                scope: environments.body,
                capability: capability,
                strict: node.strict
            ).start()
        } catch {
            guard let reason = catchValue(for: error) else { throw error }
            try rejectPromise(capability.promise, reason: reason)
        }
        return capability.promise
    }

    /// Calls a function defined by a script. A nil `this` leaves it unbound until `super` returns.
    func runUser(
        _ node: JSFunctionNode,
        closure: JSScope,
        function: JSObject,
        this: JSValue?,
        _ arguments: [JSValue],
        newTarget: JSObject?,
        recycleScopes: Bool = true
    ) throws -> JSValue {
        try runUserImpl(
            node,
            closure: closure,
            function: function,
            this: this,
            arguments,
            newTarget: newTarget,
            recycleScopes: recycleScopes,
            scopeOut: nil
        )
    }

    /// Derived constructors need the function environment after the body
    /// returns to read the `this` value initialized by `super`.
    private func runUserWithScope(
        _ node: JSFunctionNode,
        closure: JSScope,
        function: JSObject,
        this: JSValue?,
        _ arguments: [JSValue],
        newTarget: JSObject?
    ) throws -> (JSValue, JSScope) {
        var scope: JSScope?
        let value = try runUserImpl(
            node,
            closure: closure,
            function: function,
            this: this,
            arguments,
            newTarget: newTarget,
            recycleScopes: false,
            scopeOut: &scope
        )
        return (value, scope!)
    }

    private func runUserImpl(
        _ node: JSFunctionNode,
        closure: JSScope,
        function: JSObject,
        this: JSValue?,
        _ arguments: [JSValue],
        newTarget: JSObject?,
        recycleScopes: Bool,
        scopeOut: UnsafeMutablePointer<JSScope?>?
    ) throws -> JSValue {
        if recycleScopes, let this, !closure.hasWith, let code = try compiledCode(for: node) {
            if let script = function.asFunction, script.code == nil {
                script.code = Unmanaged.passUnretained(code)
            }
            return try run(code, function, this: this, arguments, newTarget: newTarget)
        }
        try requireTree(of: node)
        let savedDepth = executionState.pointee.callDepth
        guard savedDepth < limits.maximumCallDepth else { throw JSError.range("maximumCallDepth reached") }
        let hasStack = executionState.pointee.hasSourceStack
        executionState.pointee.callDepth = savedDepth + 1
        let saved = beginCode(strict: node.strict, referrer: node.dynamicImportReferrer)
        if hasStack { sourceStack?.push(node.name ?? node.inferredName, ObjectIdentifier(node)) }
        defer {
            if hasStack { sourceStack?.pop() }
            executionState.pointee.callDepth = savedDepth
            endCode(saved)
        }
        if node.formals == nil, !node.usesArguments {
            let scope = try prepareSimpleUser(
                node,
                closure: closure,
                function: function,
                this: this,
                arguments,
                newTarget: newTarget
            )
            if node.isGenerator {
                let iterator = try makeGenerator(node, function: function, scope: scope)
                if let scopeOut { scopeOut.pointee = scope }
                return .object(iterator)
            }
            do {
                let result: JSValue
                if case .returned(let value) = try executeList(node.body, in: scope) {
                    result = value
                } else {
                    result = .undefined
                }
                if let scopeOut { scopeOut.pointee = scope }
                if recycleScopes { recycleFunctionScope(scope, for: node) }
                return result
            } catch {
                if recycleScopes { recycleFunctionScope(scope, for: node) }
                throw error
            }
        }
        let environments = try prepareUser(
            node,
            closure: closure,
            function: function,
            this: this,
            arguments,
            newTarget: newTarget
        )
        func recycle() {
            guard recycleScopes else { return }
            if node.formals == nil, !node.usesArguments, environments.function === environments.body {
                recycleFunctionScope(environments.function, for: node)
                return
            }
            recycleScopeIfUnregistered(environments.body)
            if environments.function !== environments.body {
                recycleScopeIfUnregistered(environments.function)
            }
        }

        // EvaluateGeneratorBody instantiates parameters before creating the iterator.
        // Only the statements wait until the first next().
        if node.isGenerator {
            let iterator = try makeGenerator(node, function: function, scope: environments.body)
            if let scopeOut { scopeOut.pointee = environments.function }
            return .object(iterator)
        }
        do {
            let result: JSValue
            if case .returned(let value) = try executeList(node.body, in: environments.body) {
                result = value
            } else {
                result = .undefined
            }
            if let scopeOut { scopeOut.pointee = environments.function }
            recycle()
            return result
        } catch {
            recycle()
            throw error
        }
    }

    private func recycleFunctionScope(_ scope: JSScope, for node: JSFunctionNode) {
        if !node.usesDirectEval, !scope.registeredInRealm, scope.resources.isEmpty, node.reusableScope == nil
        {
            scope.reset(keepingNames: true)
            node.reusableScope = scope
        } else {
            recycleScopeIfUnregistered(scope)
        }
    }

    private func acquireFunctionScope(for node: JSFunctionNode, parent closure: JSScope) -> (JSScope, Bool) {
        if let pooled = node.reusableScope {
            node.reusableScope = nil
            pooled.enter(closure)
            return (pooled, true)
        }
        return (makeScope(parent: closure), false)
    }

    func prepareSimpleUserDirect(
        _ node: JSFunctionNode,
        closure: JSScope,
        function: JSObject?,
        this: JSValue,
        argCount: Int,
        arg0: JSValue,
        arg1: JSValue,
        arg2: JSValue,
        arg3: JSValue
    ) throws -> JSScope {
        let (scope, reused) = acquireFunctionScope(for: node, parent: closure)
        if !reused { node.scopeNames.begin(scope) }
        scope.isVarScope = true
        scope.varScopeRaw = Unmanaged.passUnretained(scope).toOpaque()
        setStaticLayout(scope, raw: Unmanaged.passUnretained(node).toOpaque(), dynamic: node.usesDirectEval)
        if !node.isArrow {
            if node.usesFunctionObject || node.kind == .derivedConstructor {
                scope.function = function
                scope.newTarget = nil
            }
            if node.usesThis || node.usesFunctionObject || node.kind == .derivedConstructor {
                if node.strict {
                    scope.thisValue = this
                } else {
                    switch this {
                    case .undefined, .null: scope.thisValue = .object(globalObject)
                    case .object: scope.thisValue = this
                    default: scope.thisValue = .object(try toObject(this))
                    }
                }
            }
        }
        let parameterCount = node.parameterIdentifiers.count
        if parameterCount > 0 {
            var v0 = argCount > 0 ? arg0 : .undefined
            scope.bindValue(named: node.parameterIdentifiers[0], &v0)
            if parameterCount > 1 {
                var v1 = argCount > 1 ? arg1 : .undefined
                scope.bindValue(named: node.parameterIdentifiers[1], &v1)
                if parameterCount > 2 {
                    var v2 = argCount > 2 ? arg2 : .undefined
                    scope.bindValue(named: node.parameterIdentifiers[2], &v2)
                    if parameterCount > 3 {
                        var v3 = argCount > 3 ? arg3 : .undefined
                        scope.bindValue(named: node.parameterIdentifiers[3], &v3)
                        if parameterCount > 4 {
                            for index in 4..<parameterCount {
                                var undefined = JSValue.undefined
                                scope.bindValue(named: node.parameterIdentifiers[index], &undefined)
                            }
                        }
                    }
                }
            }
        }
        if !reused {
            for identifier in node.varIdentifiers where !scope.bindingExists(named: identifier) {
                scope.declare(identifier, .undefined)
            }
        }
        instantiate(node.declarations, in: scope)
        if !reused, !node.usesDirectEval { node.scopeNames.finish(scope) }
        return scope
    }

    /// Runs a prepared simple user function body without keeping argument locals
    /// on the recursive native stack frame.
    @inline(never)
    func runSimpleUserBody(_ node: JSFunctionNode, scope: JSScope) throws -> JSValue {
        let savedDepth = executionState.pointee.callDepth
        let hasStack = executionState.pointee.hasSourceStack
        executionState.pointee.callDepth = savedDepth + 1
        let saved = beginCode(strict: node.strict, referrer: node.dynamicImportReferrer)
        if hasStack { sourceStack?.push(node.name ?? node.inferredName, ObjectIdentifier(node)) }
        defer {
            if hasStack { sourceStack?.pop() }
            executionState.pointee.callDepth = savedDepth
            endCode(saved)
            recycleFunctionScope(scope, for: node)
        }
        if case .returned(let value) = try executeList(node.body, in: scope) {
            return value
        }
        return .undefined
    }

    /// Evaluates a simple user function without allocating an argument array for
    /// 0 to 4 arguments. Arguments are already evaluated in the caller frame.
    func callSimpleUser(
        _ node: JSFunctionNode,
        closure: JSScope,
        function: JSObject?,
        this: JSValue,
        argCount: Int,
        arg0: JSValue = .undefined,
        arg1: JSValue = .undefined,
        arg2: JSValue = .undefined,
        arg3: JSValue = .undefined
    ) throws -> JSValue {
        try checkStack()
        guard executionState.pointee.callDepth < limits.maximumCallDepth else {
            throw JSError.range("maximumCallDepth reached")
        }
        let scope = try prepareSimpleUserDirect(
            node,
            closure: closure,
            function: function,
            this: this,
            argCount: argCount,
            arg0: arg0,
            arg1: arg1,
            arg2: arg2,
            arg3: arg3
        )
        return try runSimpleUserBody(node, scope: scope)
    }

    /// Fast FunctionDeclarationInstantiation for functions with a simple
    /// parameter list and no `arguments`/direct `eval` environment.
    private func prepareSimpleUser(
        _ node: JSFunctionNode,
        closure: JSScope,
        function: JSObject,
        this: JSValue?,
        _ arguments: [JSValue],
        newTarget: JSObject?
    ) throws -> JSScope {
        let (scope, reused) = acquireFunctionScope(for: node, parent: closure)
        if !reused { node.scopeNames.begin(scope) }
        scope.isVarScope = true
        scope.varScopeRaw = Unmanaged.passUnretained(scope).toOpaque()
        setStaticLayout(scope, raw: Unmanaged.passUnretained(node).toOpaque(), dynamic: node.usesDirectEval)
        if !node.isArrow {
            if node.usesFunctionObject || node.kind == .derivedConstructor {
                scope.function = function
                scope.newTarget = newTarget
            }
            if node.usesThis || node.usesFunctionObject || node.kind == .derivedConstructor {
                switch this {
                case nil: scope.awaitsSuper = true
                case .undefined?, .null?: scope.thisValue = node.strict ? this : .object(globalObject)
                case .object?: scope.thisValue = this
                case .some(let value): scope.thisValue = node.strict ? value : .object(try toObject(value))
                }
            }
        }
        for (index, identifier) in node.parameterIdentifiers.enumerated() {
            var value = arguments.at(index)
            scope.bindValue(named: identifier, &value)
        }
        if !reused {
            for identifier in node.varIdentifiers where !scope.bindingExists(named: identifier) {
                scope.declare(identifier, .undefined)
            }
        }
        instantiate(node.declarations, in: scope)
        if !reused, !node.usesDirectEval { node.scopeNames.finish(scope) }
        return scope
    }

    /// Performs FunctionDeclarationInstantiation for synchronous and async user functions.
    func prepareUser(
        _ node: JSFunctionNode,
        closure: JSScope,
        function: JSObject,
        this: JSValue?,
        _ arguments: [JSValue],
        newTarget: JSObject?
    ) throws -> (body: JSScope, function: JSScope) {
        let reuseScope = node.formals == nil && !node.usesArguments
        let (functionScope, reused) =
            reuseScope
            ? acquireFunctionScope(for: node, parent: closure)
            : (makeScope(parent: closure), false)
        if !reused, node.formals == nil { node.scopeNames.begin(functionScope) }
        var scope = functionScope
        scope.isVarScope = true
        scope.varScopeRaw = Unmanaged.passUnretained(scope).toOpaque()
        setStaticLayout(scope, raw: Unmanaged.passUnretained(node).toOpaque(), dynamic: node.usesDirectEval)
        if !node.isArrow {
            if node.usesFunctionObject || node.usesArguments || node.kind == .derivedConstructor {
                scope.function = function
            }
            if node.usesFunctionObject || node.kind == .derivedConstructor {
                scope.newTarget = newTarget
            }
            if node.usesThis || node.usesFunctionObject || node.usesArguments
                || node.kind == .derivedConstructor
            {
                switch this {
                case nil: scope.awaitsSuper = true
                case .undefined?, .null?: scope.thisValue = node.strict ? this : .object(globalObject)
                case .object?: scope.thisValue = this
                case .some(let value): scope.thisValue = node.strict ? value : .object(try toObject(value))
                }
            }
        }

        // The environment of the parameters. With parameter expressions in non-strict code it is nested
        // in the function environment, which then only receives variables declared by `eval`.
        if node.formals == nil {
            if reused {
                for (index, parameter) in node.parameters.enumerated() {
                    scope.declare(parameter, arguments.at(index))
                }
            } else {
                for (index, parameter) in node.parameters.enumerated() {
                    scope.declare(parameter, arguments.at(index))
                }
            }
        } else {
            if !node.strict {
                scope = makeScope(parent: scope)
                setStaticLayout(scope, node.parameterScopeLayout())
            }
            // Parameters are in their temporal dead zone until their own initializer has run.
            for name in node.parameters {
                scope.bindings[name] = JSScope.Binding(value: .undefined, initialized: false)
            }
        }
        if node.usesArguments, !node.isArrow, !node.parameters.contains("arguments") {
            let isMapped = !node.strict && node.formals == nil
            let object = arguments.withUnsafeBufferPointer {
                makeArguments($0, callee: isMapped ? function : nil)
            }
            if isMapped { mirror(node, in: scope, object, count: arguments.count) }
            scope.declare("arguments", .object(object))
        }
        var bodyScope = scope
        if let formals = node.formals {
            for (index, formal) in formals.enumerated() {
                var value =
                    formal.isRest
                    ? .object(makeArray(Array(arguments.dropFirst(index)))) : arguments.at(index)
                if case .undefined = value, let initializer = formal.element.initializer {
                    value = try evaluate(initializer, in: scope)
                }
                try bind(formal.element.pattern, to: value, mode: .parameter, in: scope)
            }
            // The body gets its own variable environment so that closures in initializers do not see it.
            bodyScope = makeScope(parent: scope)
            setStaticLayout(bodyScope, node.bodyScopeLayout())
            bodyScope.isVarScope = true
            bodyScope.varScopeRaw = Unmanaged.passUnretained(bodyScope).toOpaque()
            bodyScope.bindings.reserveCapacity(
                node.varNames.count + node.declarations.lexicals.count + node.declarations.functions.count
            )
            for name in node.varNames {
                bodyScope.declare(name, scope.binding(named: name)?.value ?? .undefined)
            }
        } else if !reused {
            for name in node.varNames where !scope.bindingExists(named: name) {
                scope.declare(name, .undefined)
            }
        }
        instantiate(node.declarations, in: bodyScope)
        if !reused, node.formals == nil, !node.usesDirectEval { node.scopeNames.finish(functionScope) }
        return (bodyScope, functionScope)
    }

    /// The arguments object of a call. Without a `callee` it is the one of strict mode code.
    func makeArguments(_ values: UnsafeBufferPointer<JSValue>, callee: JSObject?) -> JSObject {
        // The same properties always lead to the same shape.
        let place = 2 * values.count + (callee == nil ? 0 : 1)
        if place < argumentsShapes.count, let shape = argumentsShapes[place], let arrayValues,
            let throwTypeError
        {
            let sizeClass = JSSlotBuffer.sizeClass(for: Int(shape.slotCount))
            let slots = JSSlotBuffer.allocate(sizeClass)
            if let start = values.baseAddress {
                slots.initializeCopies(of: start, count: values.count)
            }
            let rest = slots + values.count
            rest.initialize(to: .number(Double(values.count)))
            (rest + 1).initialize(to: .object(arrayValues))
            (rest + 2).initialize(to: .object(callee ?? throwTypeError))
            assert(Int(shape.slotCount) == values.count + (callee == nil ? 4 : 3))
            if callee == nil { (rest + 3).initialize(to: .object(throwTypeError)) }
            let object = JSObject(
                prototype: objectPrototype,
                kind: .arguments,
                shape: shape,
                slots,
                sizeClass
            )
            realm.add(object)
            return object
        }
        let object = makeObject(prototype: objectPrototype, kind: .arguments)
        for (index, value) in values.enumerated() {
            object.defineOwn(String(index), JSProperty(slot: .data(value)))
        }
        object.defineOwn("length", .hidden(.number(Double(values.count))))
        if let arrayValues { object.defineOwn(.symbol(symbols.iterator), .hidden(.object(arrayValues))) }
        if let callee {
            object.defineOwn("callee", .hidden(.object(callee)))
        } else {
            object.defineOwn(
                "callee",
                JSProperty(
                    slot: .accessor(getter: throwTypeError, setter: throwTypeError),
                    writable: false,
                    enumerable: false,
                    configurable: false
                )
            )
        }
        if arrayValues != nil, throwTypeError != nil, !object.shape.isDictionary {
            while argumentsShapes.count <= place { argumentsShapes.append(nil) }
            argumentsShapes[place] = object.shape
        }
        return object
    }

    /// Makes the first `count` elements of an arguments object stand for the parameters in `scope`.
    func mirror(_ node: JSFunctionNode, in scope: JSScope, _ object: JSObject, count: Int) {
        guard count > 0, !node.parameters.isEmpty else { return }
        let extra = object.ensureExtra()
        extra.parameterScope = scope
        extra.mappedParameters = JSMappedParameters(node.mirroredParameters, count: count)
        registerScope(scope)
    }

    // MARK: Declarations

    func instantiate(_ declarations: JSDeclarations, in scope: JSScope) {
        guard !declarations.isEmpty else { return }
        scope.bindings.reserveCapacity(
            scope.bindings.count + declarations.lexicals.count + declarations.functions.count
        )
        for lexical in declarations.lexicals {
            scope.setBinding(
                named: lexical.name,
                JSScope.Binding(
                    value: .undefined,
                    initialized: false,
                    mutable: !lexical.isConstant,
                    lexical: true
                )
            )
        }
        for node in declarations.functions {
            scope.declare(node.declarationName, .object(makeFunction(node, scope: scope)))
        }
    }

    func instantiateModuleDeclarations(of program: JSProgramNode, in scope: JSScope) {
        for name in program.varNames {
            scope.declare(name, .undefined)
        }
        instantiate(program.declarations, in: scope)
    }

    /// `GlobalDeclarationInstantiation`.
    private func instantiateGlobalDeclarations(of program: JSProgramNode) throws {
        let functionNames = program.declarations.functions.compactMap(\.name)
        for lexical in program.declarations.lexicals {
            let existing = globalObject.ownProperty(lexical.name)
            if globalScope.bindings[lexical.name] != nil
                || (existing != nil && existing?.configurable == false)
            {
                throw JSThrow(
                    value: .object(makeError("SyntaxError", "'\(lexical.name)' has already been declared"))
                )
            }
        }
        for name in program.varNames + functionNames where globalScope.bindings[name] != nil {
            throw JSThrow(value: .object(makeError("SyntaxError", "'\(name)' has already been declared")))
        }
        for name in functionNames where !canDeclareGlobalFunction(name) {
            throw JSError.type("cannot declare global function '\(name)'")
        }
        for name in program.varNames where globalObject.ownProperty(name) == nil && !globalObject.extensible {
            throw JSError.type("cannot declare global variable '\(name)'")
        }
        // A later script may shadow a previously resolved global property.
        if !program.declarations.lexicals.isEmpty { bindingEpoch &+= 1 }
        for lexical in program.declarations.lexicals {
            globalScope.bindings[lexical.name] = JSScope.Binding(
                value: .undefined,
                initialized: false,
                mutable: !lexical.isConstant
            )
        }
        globalScope.fixLayout()
        for node in program.declarations.functions {
            guard let name = node.name else { continue }
            createGlobalFunctionBinding(
                name,
                .object(makeFunction(node, scope: globalScope)),
                deletable: false
            )
        }
        for name in program.varNames where globalObject.ownProperty(name) == nil {
            globalObject.defineOwn(name, JSProperty(slot: .data(.undefined), configurable: false))
        }
    }

    /// `CanDeclareGlobalFunction`.
    private func canDeclareGlobalFunction(_ name: String) -> Bool {
        guard let existing = globalObject.ownProperty(name) else { return globalObject.extensible }
        if existing.configurable { return true }
        if case .data = existing.slot { return existing.writable && existing.enumerable }
        return false
    }

    /// `CreateGlobalFunctionBinding`.
    private func createGlobalFunctionBinding(_ name: String, _ function: JSValue, deletable: Bool) {
        if let existing = globalObject.ownProperty(name), !existing.configurable {
            // A non-configurable global keeps its attributes and takes the new function as its value.
            var updated = existing
            updated.slot = .data(function)
            globalObject.defineOwn(name, updated)
        } else {
            globalObject.defineOwn(name, JSProperty(slot: .data(function), configurable: deletable))
        }
    }

    // MARK: Identifier resolution

    private enum JSStaticResolution {
        case found(raw: UnsafeMutableRawPointer, slot: Int)
        case missing
        case dynamic
    }

    /// Returns the cached static resolution when its layout and slot are still valid.
    @inline(__always)
    func fastCachedStaticResolution(
        _ identifier: JSIdentifier,
        in scope: JSScope
    ) -> (raw: UnsafeMutableRawPointer, slot: Int)? {
        guard let layout = scope.layoutID, !scope.hasDynamicLayout, !scope.hasWith,
            scope.objectRaw == nil, identifier.packed != nil,
            identifier.staticLayout == layout, identifier.staticEpoch == bindingEpoch,
            identifier.staticTargetLayout != nil
        else { return nil }
        let delta = Int(identifier.staticDelta)
        guard delta >= 0, delta <= scope.scopeDepth else { return nil }
        var raw = Unmanaged.passUnretained(scope).toOpaque()
        var remaining = delta
        while remaining > 0 {
            let current = Unmanaged<JSScope>.fromOpaque(raw).takeUnretainedValue()
            if current.hasDynamicLayout || current.objectRaw != nil { return nil }
            guard let parent = current.parentRaw else { return nil }
            raw = parent
            remaining -= 1
        }
        let target = Unmanaged<JSScope>.fromOpaque(raw).takeUnretainedValue()
        guard target.layoutID == identifier.staticTargetLayout, !target.hasDynamicLayout else {
            return nil
        }
        let slot = Int(identifier.staticSlot)
        if slot >= 0, target.objectRaw != nil { return nil }
        if slot < 0, target.objectRaw == nil || target.isWith { return nil }
        return (raw, slot)
    }

    /// The cache remembers a binding's location, never the property's value.
    /// Recheck global data properties on each read. Getters, deletions and
    /// inherited names continue through the full environment lookup.
    @inline(__always)
    private func fastStaticBindingValue(_ identifier: JSIdentifier, in scope: JSScope) -> JSValue? {
        guard let resolved = fastCachedStaticResolution(identifier, in: scope) else { return nil }
        let target = Unmanaged<JSScope>.fromOpaque(resolved.raw).takeUnretainedValue()
        if resolved.slot < 0 {
            guard let raw = target.objectRaw else { return nil }
            let object = Unmanaged<JSObject>.fromOpaque(raw).takeUnretainedValue()
            if let value = object.value(at: identifier.objectPlace) { return value }
            guard let packed = identifier.packed,
                let located = locateData(object, .string(.unpackPackedASCII(packed)))
            else { return nil }
            identifier.objectPlace = located.place
            return located.value
        }
        // Seed the same-scope shortcut used by the evaluator. A reused
        // function layout can resolve to a different activation each call.
        if target === scope {
            identifier.cachedScopeRaw = resolved.raw
            identifier.cachedSlot = resolved.slot
        }
        return target.cachedBindingValue(slot: resolved.slot, identifier: identifier)
    }

    /// Walks a fixed lexical chain once and records the resolution on the identifier.
    private func resolveStaticBinding(
        _ identifier: JSIdentifier,
        in scope: JSScope
    ) throws -> JSStaticResolution {
        let startRaw = Unmanaged.passUnretained(scope).toOpaque()
        let startLayout = scope.layoutID
        var raw = startRaw
        var delta = 0
        while true {
            let current = Unmanaged<JSScope>.fromOpaque(raw).takeUnretainedValue()
            if current.hasDynamicLayout { return .dynamic }
            if let objectRaw = current.objectRaw {
                let object = Unmanaged<JSObject>.fromOpaque(objectRaw).takeUnretainedValue()
                if try hasProperty(object, identifier) {
                    if current.isWith { return .dynamic }
                    if let startLayout, let targetLayout = current.layoutID {
                        identifier.staticLayout = startLayout
                        identifier.staticTargetLayout = targetLayout
                        identifier.staticDelta = Int32(delta)
                        identifier.staticSlot = -1
                        identifier.staticEpoch = bindingEpoch
                    }
                    return .found(raw: raw, slot: -1)
                }
            } else {
                let (found, slot) = current.containsBindingAndSlot(named: identifier)
                if found {
                    if let startLayout, let targetLayout = current.layoutID {
                        identifier.staticLayout = startLayout
                        identifier.staticTargetLayout = targetLayout
                        identifier.staticDelta = Int32(delta)
                        identifier.staticSlot = Int32(slot)
                        identifier.staticEpoch = bindingEpoch
                    }
                    if delta == 0 {
                        identifier.cachedScopeRaw = startRaw
                        identifier.cachedSlot = slot
                    }
                    return .found(raw: raw, slot: slot)
                }
            }
            guard let parentRaw = current.parentRaw else { return .missing }
            raw = parentRaw
            delta += 1
        }
    }

    /// Finds the scope that binds `name` as a non-owning pointer, or nil.
    func lookupRaw(_ identifier: JSIdentifier, in scope: JSScope) throws -> UnsafeMutableRawPointer? {
        let startRaw = Unmanaged.passUnretained(scope).toOpaque()
        if scope.objectRaw == nil, !scope.hasWith, identifier.cachedScopeRaw == startRaw,
            scope.hasBinding(named: identifier, slot: identifier.cachedSlot)
        {
            return startRaw
        }
        let canStatic =
            scope.layoutID != nil && !scope.hasDynamicLayout && !scope.hasWith
            && scope.objectRaw == nil && identifier.packed != nil
        if canStatic {
            if let resolved = fastCachedStaticResolution(identifier, in: scope) {
                if resolved.slot >= 0 {
                    let holder = Unmanaged<JSScope>.fromOpaque(resolved.raw).takeUnretainedValue()
                    if holder.hasBinding(named: identifier, slot: resolved.slot) {
                        identifier.cachedScopeRaw = resolved.raw
                        identifier.cachedSlot = resolved.slot
                        return resolved.raw
                    }
                } else {
                    let holder = Unmanaged<JSScope>.fromOpaque(resolved.raw).takeUnretainedValue()
                    if let objectRaw = holder.objectRaw {
                        let object = Unmanaged<JSObject>.fromOpaque(objectRaw).takeUnretainedValue()
                        if try hasProperty(object, identifier) {
                            identifier.cachedScopeRaw = resolved.raw
                            identifier.cachedSlot = -1
                            return resolved.raw
                        }
                        identifier.staticLayout = nil
                    }
                }
            }
            switch try resolveStaticBinding(identifier, in: scope) {
            case .found(let raw, let slot):
                identifier.cachedScopeRaw = raw
                identifier.cachedSlot = slot
                return raw
            case .missing:
                identifier.staticLayout = nil
                return nil
            case .dynamic:
                break
            }
        }
        let canCache = scope.objectRaw == nil && !scope.hasWith && identifier.packed != nil
        if canCache, identifier.cachedScopeRaw == startRaw, identifier.cachedSlot >= 0,
            scope.hasBinding(named: identifier, slot: identifier.cachedSlot)
        {
            return startRaw
        }
        var raw = startRaw
        while true {
            let current = Unmanaged<JSScope>.fromOpaque(raw).takeUnretainedValue()
            if let objectRaw = current.objectRaw {
                let object = Unmanaged<JSObject>.fromOpaque(objectRaw).takeUnretainedValue()
                if try hasProperty(object, identifier) {
                    if !current.isWith { return raw }
                    if try !isUnscopable(identifier.name, in: current, object) { return raw }
                }
            } else if canCache, raw == startRaw {
                let (found, slot) = current.containsBindingAndSlot(named: identifier)
                if found {
                    identifier.cachedScopeRaw = startRaw
                    identifier.cachedSlot = slot
                    return raw
                }
            } else if current.bindingExists(named: identifier) {
                return raw
            }
            guard let parentRaw = current.parentRaw else { return nil }
            raw = parentRaw
        }
    }

    /// Finds the scope that binds `name`, or nil when the reference is unresolvable.
    func lookup(_ identifier: JSIdentifier, in scope: JSScope) throws -> JSScope? {
        guard let raw = try lookupRaw(identifier, in: scope) else { return nil }
        return Unmanaged<JSScope>.fromOpaque(raw).takeUnretainedValue()
    }

    func lookup(_ name: String, in scope: JSScope) throws -> JSScope? {
        try lookup(JSIdentifier(name), in: scope)
    }

    /// Traverses an object environment once, returning whether the property
    /// exists and its value. A property getter runs only after `HasBinding`.
    func propertyBinding(_ object: JSObject, _ identifier: JSIdentifier) throws -> (Bool, JSValue) {
        if let proxy = object.proxy {
            let key = JSPropertyKey.string(JSString(identifier.name))
            guard try hasProperty(proxy: proxy, key) else { return (false, .undefined) }
            return (true, try get(proxy: proxy, key, receiver: .object(object)))
        }
        if let value = object.fastOwnDataValue(identifier) { return (true, value) }
        if object.fastContainsOwn(identifier) != false, let property = object.ownProperty(identifier.name) {
            return try propertyBindingValue(property, object: object)
        }
        var current = prototype(of: object)
        while let holder = current {
            if let value = holder.fastOwnDataValue(identifier) { return (true, value) }
            if let proxy = holder.proxy {
                let key = JSPropertyKey.string(JSString(identifier.name))
                guard try hasProperty(proxy: proxy, key) else { return (false, .undefined) }
                return (true, try get(proxy: proxy, key, receiver: .object(object)))
            }
            if holder.fastContainsOwn(identifier) != false, let property = holder.ownProperty(identifier.name)
            {
                return try propertyBindingValue(property, object: object)
            }
            current = prototype(of: holder)
        }
        return (false, .undefined)
    }

    private func propertyBindingValue(_ property: JSProperty, object: JSObject) throws -> (Bool, JSValue) {
        switch property.slot {
        case .data(let value): return (true, value)
        case .accessor(let getter, _):
            guard let getter else { return (true, .undefined) }
            return (true, try call(.object(getter), this: .object(object), []))
        case .host(let accessor): return (true, realm.adopt(accessor.getter()))
        }
    }

    /// Resolves an identifier in one scope walk. `withObject` is the receiver
    /// supplied by a `with` environment, otherwise `this` is undefined.
    func resolveIdentifier(_ identifier: JSIdentifier, in scope: JSScope) throws -> (
        value: JSValue, withObject: JSObject?
    ) {
        var raw = Unmanaged.passUnretained(scope).toOpaque()
        while true {
            let current = Unmanaged<JSScope>.fromOpaque(raw).takeUnretainedValue()
            if let objectRaw = current.objectRaw {
                let object = Unmanaged<JSObject>.fromOpaque(objectRaw).takeUnretainedValue()
                if current.isWith {
                    if try hasProperty(object, identifier),
                        try !isUnscopable(identifier.name, in: current, object)
                    {
                        return (try readBinding(identifier, in: current), object)
                    }
                } else {
                    let (found, value) = try propertyBinding(object, identifier)
                    if found { return (value, nil) }
                }
            } else {
                switch current.bindingLookup(named: identifier) {
                case .missing: break
                case .value(let value): return (value, nil)
                case .uninitialized:
                    throw JSError.reference("cannot access '\(identifier.name)' before initialization")
                case .imported:
                    guard let imported = current.importedBinding(named: identifier) else {
                        throw JSError.reference("cannot access '\(identifier.name)' before initialization")
                    }
                    return (try readBinding(imported.name, in: imported.scope), nil)
                }
            }
            guard let parentRaw = current.parentRaw else { break }
            raw = parentRaw
        }
        throw JSError.reference("'\(identifier.name)' is not defined")
    }

    func resolveIdentifier(_ name: String, in scope: JSScope) throws -> (
        value: JSValue, withObject: JSObject?
    ) {
        try resolveIdentifier(JSIdentifier(name), in: scope)
    }

    /// Whether the `Symbol.unscopables` object of a `with` target hides `name`.
    private func isUnscopable(_ name: String, in scope: JSScope, _ object: JSObject) throws -> Bool {
        guard scope.isWith, !hasNoUnscopablesOnChain(object),
            case .object(let blocked) = try get(object, .symbol(symbols.unscopables))
        else {
            return false
        }
        return JSInterpreter.toBoolean(try get(blocked, name))
    }

    /// True when no object on `object`'s prototype chain can supply `Symbol.unscopables`: no proxies,
    /// no host properties, no symbol keys, and no lazy properties.
    @inline(__always)
    func hasNoUnscopablesOnChain(_ object: JSObject) -> Bool {
        var current: JSObject? = object
        while let candidate = current {
            if candidate.isProxy || candidate.hostProperties != nil
                || candidate.shape.flags.contains(.hasSymbols)
                || candidate.shape.flags.contains(.hasLazy)
            {
                return false
            }
            current = candidate.prototypeRef?.takeUnretainedValue()
        }
        return true
    }

    func readBinding(_ identifier: JSIdentifier, in holder: JSScope) throws -> JSValue {
        if let objectRaw = holder.objectRaw {
            let object = Unmanaged<JSObject>.fromOpaque(objectRaw).takeUnretainedValue()
            // An unscopables getter can delete the property after HasBinding. A `with` target is
            // asked again, which a proxy observes.
            if holder.isWith || strict, try !hasProperty(object, identifier) {
                guard !strict else { throw JSError.reference("'\(identifier.name)' is not defined") }
                return .undefined
            }
            return try get(object, identifier.name)
        }
        switch holder.bindingLookup(named: identifier) {
        case .missing: return .undefined
        case .value(let value): return value
        case .uninitialized:
            throw JSError.reference("cannot access '\(identifier.name)' before initialization")
        case .imported:
            guard let imported = holder.importedBinding(named: identifier) else {
                throw JSError.reference("cannot access '\(identifier.name)' before initialization")
            }
            return try readBinding(imported.name, in: imported.scope)
        }
    }

    func readBinding(_ name: String, in holder: JSScope) throws -> JSValue {
        if let objectRaw = holder.objectRaw {
            let object = Unmanaged<JSObject>.fromOpaque(objectRaw).takeUnretainedValue()
            // An unscopables getter can delete the property after HasBinding. A `with` target is
            // asked again, which a proxy observes.
            if holder.isWith || strict, try !hasProperty(object, name) {
                guard !strict else { throw JSError.reference("'\(name)' is not defined") }
                return .undefined
            }
            return try get(object, name)
        }
        switch holder.bindingLookup(named: name) {
        case .missing: return .undefined
        case .value(let value): return value
        case .uninitialized:
            throw JSError.reference("cannot access '\(name)' before initialization")
        case .imported:
            guard let imported = holder.importedBinding(named: name) else {
                throw JSError.reference("cannot access '\(name)' before initialization")
            }
            return try readBinding(imported.name, in: imported.scope)
        }
    }

    /// Fast path for reading an identifier value without building a reference tuple.
    func readIdentifier(_ identifier: JSIdentifier, in scope: JSScope) throws -> JSValue {
        if let value = fastStaticBindingValue(identifier, in: scope) { return value }
        let canStatic =
            scope.layoutID != nil && !scope.hasDynamicLayout && !scope.hasWith
            && scope.objectRaw == nil && identifier.packed != nil
        if canStatic {
            switch try resolveStaticBinding(identifier, in: scope) {
            case .found(let raw, let slot):
                let holder = Unmanaged<JSScope>.fromOpaque(raw).takeUnretainedValue()
                if slot >= 0 {
                    switch holder.bindingLookup(named: identifier, slot: slot) {
                    case .value(let value): return value
                    case .uninitialized:
                        throw JSError.reference("cannot access '\(identifier.name)' before initialization")
                    case .imported:
                        guard let imported = holder.importedBinding(named: identifier) else {
                            throw JSError.reference(
                                "cannot access '\(identifier.name)' before initialization"
                            )
                        }
                        return try readBinding(imported.name, in: imported.scope)
                    case .missing: break
                    }
                } else if let objectRaw = holder.objectRaw, !holder.isWith {
                    let object = Unmanaged<JSObject>.fromOpaque(objectRaw).takeUnretainedValue()
                    let (found, value) = try propertyBinding(object, identifier)
                    if found { return value }
                    identifier.staticLayout = nil
                }
            case .missing:
                identifier.staticLayout = nil
                throw JSError.reference("'\(identifier.name)' is not defined")
            case .dynamic:
                break
            }
        }
        let startRaw = Unmanaged.passUnretained(scope).toOpaque()
        let canCache = scope.objectRaw == nil && !scope.hasWith && identifier.packed != nil
        if canCache, identifier.cachedScopeRaw == startRaw, identifier.cachedSlot >= 0,
            let value = scope.cachedBindingValue(slot: identifier.cachedSlot, identifier: identifier)
        {
            return value
        }
        var raw = startRaw
        while true {
            let current = Unmanaged<JSScope>.fromOpaque(raw).takeUnretainedValue()
            if let objectRaw = current.objectRaw {
                let object = Unmanaged<JSObject>.fromOpaque(objectRaw).takeUnretainedValue()
                if current.isWith {
                    if try hasProperty(object, identifier),
                        try !isUnscopable(identifier.name, in: current, object)
                    {
                        return try readBinding(identifier, in: current)
                    }
                } else {
                    let (found, value) = try propertyBinding(object, identifier)
                    if found { return value }
                }
            } else if canCache, raw == startRaw {
                let (lookup, slot) = current.bindingLookupAndSlot(named: identifier)
                switch lookup {
                case .missing: break
                case .value(let value):
                    identifier.cachedScopeRaw = startRaw
                    identifier.cachedSlot = slot
                    return value
                case .uninitialized:
                    throw JSError.reference("cannot access '\(identifier.name)' before initialization")
                case .imported:
                    guard let imported = current.importedBinding(named: identifier) else {
                        throw JSError.reference("cannot access '\(identifier.name)' before initialization")
                    }
                    return try readBinding(imported.name, in: imported.scope)
                }
            } else {
                switch current.bindingLookup(named: identifier) {
                case .missing: break
                case .value(let value): return value
                case .uninitialized:
                    throw JSError.reference("cannot access '\(identifier.name)' before initialization")
                case .imported:
                    guard let imported = current.importedBinding(named: identifier) else {
                        throw JSError.reference("cannot access '\(identifier.name)' before initialization")
                    }
                    return try readBinding(imported.name, in: imported.scope)
                }
            }
            guard let parentRaw = current.parentRaw else { break }
            raw = parentRaw
        }
        throw JSError.reference("'\(identifier.name)' is not defined")
    }

    func readIdentifier(_ name: String, in scope: JSScope) throws -> JSValue {
        try readIdentifier(JSIdentifier(name), in: scope)
    }

    /// `PutValue` for an identifier reference that was resolved to `holder` before its value was computed.
    func writeBinding(_ identifier: JSIdentifier, _ value: JSValue, inRaw holderRaw: UnsafeMutableRawPointer?)
        throws
    {
        guard let holderRaw else {
            guard !strict else { throw JSError.reference("'\(identifier.name)' is not defined") }
            _ = try set(globalObject, identifier.name, value, receiver: .object(globalObject))
            return
        }
        let holder = Unmanaged<JSScope>.fromOpaque(holderRaw).takeUnretainedValue()
        guard let objectRaw = holder.objectRaw else {
            if !holder.hasWith, identifier.cachedScopeRaw == holderRaw,
                holder.writeCachedBinding(slot: identifier.cachedSlot, identifier: identifier, value)
            {
                return
            }
            _ = try holder.withBinding(named: identifier) { binding in
                guard binding.initialized else {
                    throw JSError.reference("cannot access '\(identifier.name)' before initialization")
                }
                guard binding.mutable else {
                    if binding.flags.contains(.throwsOnAssignment) || strict {
                        throw JSError.type("assignment to constant variable '\(identifier.name)'")
                    }
                    return
                }
                binding.value = value
            }
            return
        }
        let object = Unmanaged<JSObject>.fromOpaque(objectRaw).takeUnretainedValue()
        // In strict code the binding must still exist when the assignment happens,
        // and `with` environments always perform `HasProperty` (observable on Proxies).
        if holder.isWith || strict, try !hasProperty(object, identifier), strict {
            throw JSError.reference("'\(identifier.name)' is not defined")
        }
        if !holder.isWith, overwriteOwnData(object, identifier, value) { return }
        let accepted = try set(object, identifier.name, value, receiver: .object(object))
        if !accepted, strict {
            throw JSError.type("cannot assign to read-only property '\(identifier.name)'")
        }
    }

    func writeBinding(_ identifier: JSIdentifier, _ value: JSValue, in holder: JSScope?) throws {
        try writeBinding(identifier, value, inRaw: holder.map { Unmanaged.passUnretained($0).toOpaque() })
    }

    func writeBinding(_ name: String, _ value: JSValue, in holder: JSScope?) throws {
        try writeBinding(JSIdentifier(name), value, in: holder)
    }

    static var missingThis: JSError { .reference("'super' must be called before 'this' is used") }

    func thisValue(in scope: JSScope) throws -> JSValue {
        var current: JSScope? = scope
        while let candidate = current {
            if let value = candidate.thisValue { return value }
            if candidate.awaitsSuper {
                throw JSInterpreter.missingThis
            }
            current = candidate.parent
        }
        return .undefined
    }

    func importMeta(in scope: JSScope) throws -> JSValue {
        var current: JSScope? = scope
        while let candidate = current {
            if let metadata = candidate.importMeta { return .object(metadata) }
            current = candidate.parent
        }
        throw JSError.syntax("'import.meta' is only valid in modules")
    }

    func varScope(of scope: JSScope) -> JSScope {
        var current = scope
        while !current.isVarScope, let parent = current.parent { current = parent }
        return current
    }

    // MARK: Eval

    /// `PerformEval`. `callerScope` is set for a direct call.
    func performEval(_ argument: JSValue, callerScope: JSScope?) throws -> JSValue {
        let source: JSString
        let fromObject: Bool
        switch argument {
        case .string(let text):
            source = text
            fromObject = false
        case .object(let object):
            guard let text = getCodeForEval?(object) else { return argument }
            source = JSString(text)
            fromObject = true
        default:
            return argument
        }
        if try allowsEval?(source, fromObject) == false {
            throw JSThrow(value: .object(makeError("EvalError", "String compilation blocked by policy")))
        }
        let isDirect = callerScope != nil
        var context = JSParser.EvalContext()
        // Both forms of eval keep the ScriptOrModule of the running code.
        let referrer = activeReferrer
        context.dynamicImportReferrer = referrer
        if let callerScope, let function = functionScope(of: callerScope)?.function {
            context.allowsNewTarget = true
            context.allowsSuperProperty = function.homeObject != nil
            if let node = function.asFunction?.node {
                context.allowsSuperCall = node.kind == .derivedConstructor
                context.forbidsArguments = node.forbidsArguments
            }
        }
        var hasEnclosingPrivateNames = false
        var enclosing = callerScope
        while let scope = enclosing {
            if scope.object == nil, !scope.privateNames.isEmpty {
                hasEnclosingPrivateNames = true
                for name in scope.privateNames { context.privateNames.insert(JSString(name.name)) }
            }
            enclosing = scope.parent
        }
        let evalStrict = isDirect && strict
        let cacheKey: DynamicCodeCache.EvalKey? =
            hasEnclosingPrivateNames
            ? nil
            : DynamicCodeCache.EvalKey(
                source: source,
                strict: evalStrict,
                isDirect: isDirect,
                allowsNewTarget: context.allowsNewTarget,
                allowsSuperProperty: context.allowsSuperProperty,
                allowsSuperCall: context.allowsSuperCall,
                forbidsArguments: context.forbidsArguments,
                referrer: DynamicCodeCache.ReferrerKey(referrer)
            )
        let entry: DynamicCodeCache.EvalEntry?
        let program: JSProgramNode
        if let cacheKey, let cached = dynamicCodeCache.evalEntry(for: cacheKey) {
            entry = cached
            program = cached.program
        } else {
            do {
                var hasTaggedTemplate = false
                program = try parse(
                    source.text,
                    strict: evalStrict,
                    context: context,
                    hasTaggedTemplate: &hasTaggedTemplate
                )
                if let cacheKey, !hasTaggedTemplate {
                    let created = DynamicCodeCache.EvalEntry(program: program, byteCount: source.byteCount)
                    dynamicCodeCache.storeEval(created, for: cacheKey)
                    entry = created
                } else {
                    entry = nil
                }
            } catch let failure as JSSyntaxFailure {
                throw JSThrow(value: .object(makeError("SyntaxError", failure.message)))
            }
        }
        if !isDirect, let value = try runIndirectly(program, entry: entry) { return value }
        let outer = callerScope ?? globalScope
        let scope = makeScope(parent: outer)
        let variables: JSScope
        if program.strict {
            scope.isVarScope = true
            variables = scope
        } else {
            variables = varScope(of: outer)
        }
        if isDirect {
            // Declarations from eval can change an existing scope's binding layout.
            variables.hasDynamicLayout = true
            bindingEpoch &+= 1
        }
        try checkEvalDeclarations(of: program, from: outer, to: variables)
        let isGlobal = variables === globalObjectScope
        instantiate(JSDeclarations(lexicals: program.declarations.lexicals), in: scope)
        for node in program.declarations.functions {
            guard let name = node.name else { continue }
            let function = makeFunction(node, scope: scope)
            if isGlobal {
                createGlobalFunctionBinding(name, .object(function), deletable: true)
            } else if let object = variables.object {
                object.defineOwn(name, JSProperty(slot: .data(.object(function))))
            } else if variables.bindings[name] != nil {
                variables.bindings[name]?.value = .object(function)
            } else {
                variables.bindings[name] = JSScope.Binding(
                    value: .object(function),
                    deletable: !program.strict
                )
            }
        }
        if let object = variables.object {
            for name in program.varNames where object.ownProperty(name) == nil {
                object.defineOwn(name, JSProperty(slot: .data(.undefined)))
            }
        } else {
            for name in program.varNames where variables.bindings[name] == nil {
                variables.bindings[name] = JSScope.Binding(value: .undefined, deletable: !program.strict)
            }
        }
        let savedStrict = strict
        strict = program.strict
        defer { strict = savedStrict }
        if case .normal(let value) = try executeList(program.body, in: scope) { return value ?? .undefined }
        return .undefined
    }

    private static func isSimpleIndirectEval(_ body: [JSStatement]) -> Bool {
        guard body.count <= 4 else { return false }
        for statement in body {
            var current = statement
            if case .located(_, let inner) = current { current = inner }
            switch current {
            case .expression, .variable, .function, .classDeclaration: continue
            default: return false
            }
        }
        return true
    }

    /// Runs the source of an indirect `eval`. Returns nil, with nothing done, if the evaluator has to do it.
    private func runIndirectly(
        _ program: JSProgramNode,
        entry: DynamicCodeCache.EvalEntry?
    ) throws -> JSValue? {
        let node: JSFunctionNode
        if let entry, entry.indirectPrepared {
            guard let cachedNode = entry.indirectNode else { return nil }
            node = cachedNode
        } else if let entry, !entry.indirectSeen, Self.isSimpleIndirectEval(program.body) {
            entry.indirectSeen = true
            return nil
        } else {
            var code = JSProgramCode(keepsValue: true)
            if !program.strict { code.functions = program.declarations.functions }
            let created = program.function(code)
            if program.strict {
                created.varNames = program.varNames
                created.declarations = program.declarations
            } else {
                created.declarations = JSDeclarations(lexicals: program.declarations.lexicals)
            }
            guard try compiledCode(for: created) != nil else {
                entry?.indirectPrepared = true
                return nil
            }
            entry?.indirectNode = created
            entry?.indirectPrepared = true
            node = created
        }
        if !program.strict {
            try checkEvalDeclarations(of: program, from: globalScope, to: globalObjectScope)
            // The code gives them their values.
            for function in node.program?.functions ?? [] {
                createGlobalFunctionBinding(function.declarationName, .undefined, deletable: true)
            }
            for name in program.varNames where globalObject.ownProperty(name) == nil {
                globalObject.defineOwn(name, JSProperty(slot: .data(.undefined)))
            }
        }
        return try run(node, in: globalScope)
    }

    /// The part of `EvalDeclarationInstantiation` that can fail, for code whose variables go to `variables`.
    private func checkEvalDeclarations(
        of program: JSProgramNode,
        from outer: JSScope,
        to variables: JSScope
    ) throws {
        let functionNames = program.declarations.functions.compactMap(\.name)
        if !program.strict {
            let declared = program.varNames + functionNames
            var current: JSScope? = outer
            while let candidate = current, candidate !== variables {
                if candidate.object == nil, !candidate.isCatchParameter,
                    let name = declared.first(where: { candidate.bindings[$0] != nil })
                {
                    throw JSThrow(
                        value: .object(makeError("SyntaxError", "'\(name)' has already been declared"))
                    )
                }
                current = candidate.parent
            }
            if let name = declared.first(where: { variables.bindings[$0]?.flags.contains(.lexical) == true })
            {
                throw JSThrow(value: .object(makeError("SyntaxError", "'\(name)' has already been declared")))
            }
        }
        let isGlobal = variables === globalObjectScope
        if isGlobal {
            for name in functionNames where !canDeclareGlobalFunction(name) {
                throw JSError.type("cannot declare global function '\(name)'")
            }
            for name in program.varNames
            where globalObject.ownProperty(name) == nil && !globalObject.extensible {
                throw JSError.type("cannot declare global variable '\(name)'")
            }
        }
    }
}
