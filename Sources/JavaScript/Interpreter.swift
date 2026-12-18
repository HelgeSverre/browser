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

/// The well-known symbols of a realm.
struct JSWellKnownSymbols {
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

    let limits: JSExecutionLimits
    let realm = JSRealm()
    var stepsRemaining = 0
    var interruptionRequested: (@Sendable () -> Bool)?
    var redactThrownValues = false
    var sourceStack: JSSourceStack?
    var captureException: ((JSValue?) -> Void)?
    var activations = 0
    private var stackLimit = NativeStackLimit()
    var callDepth = 0
    /// Whether the running code is strict mode code.
    var strict = false
    var nextAsyncModuleOrder = 0

    let objectPrototype: JSObject
    let functionPrototype: JSObject
    let asyncFunctionPrototype: JSObject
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
    let regExpPrototype: JSObject
    let arrayBufferPrototype: JSObject
    let typedArrayPrototype: JSObject
    var typedArrayIntrinsics: [JSTypedElementKind: (prototype: JSObject, constructor: JSObject)] = [:]
    let dataViewPrototype: JSObject
    let symbols = JSWellKnownSymbols()
    /// The global symbol registry behind `Symbol.for`.
    var symbolRegistry: [String: JSSymbol] = [:]
    let errorPrototype: JSObject
    var nativeErrorPrototypes: [String: JSObject] = [:]
    let globalObject: JSObject
    /// The object environment record of the global object. `var` and function declarations live here.
    let globalObjectScope: JSScope
    /// The declarative environment record for global `let` and `const` bindings.
    let globalScope: JSScope
    var evalFunction: JSObject?
    /// `%ThrowTypeError%`.
    var throwTypeError: JSObject?
    /// `%Array.prototype.values%`, which arguments objects share as their iterator method.
    var arrayValues: JSObject?
    var generatorPrototypeObject = JSObject(prototype: nil)
    var generatorFunctionPrototype = JSObject(prototype: nil)
    var promiseConstructor: JSObject?
    /// `%ArrayIteratorPrototype%`. Its prototype is `%IteratorPrototype%`.
    var arrayIteratorPrototypeObject = JSObject(prototype: nil)
    var makeHostException: ((JSInterpreter, JSHostException) -> JSObject)?
    var hostFunctions: [JSString: ([JSValue]) throws -> JSValue] = [:]
    var dynamicImportHandler: JSDynamicImportHandler?
    /// A FIFO with a moving read index. Cleared slots release consumed callbacks and reactions eagerly;
    /// compaction only moves the remaining suffix after enough entries have been consumed.
    private var jobs: [JSJob?] = []
    private var nextJobIndex = 0
    private var isPerformingMicrotaskCheckpoint = false
    var promiseRejectionTracker: ((JSPromiseRejectionEvent) -> Void)?

    init(limits: JSExecutionLimits) {
        self.limits = limits
        objectPrototype = JSObject(prototype: nil)
        functionPrototype = JSObject(prototype: objectPrototype, kind: .function)
        asyncFunctionPrototype = JSObject(prototype: functionPrototype)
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
        globalObjectScope.thisValue = .object(globalObject)
        for object in [
            objectPrototype, functionPrototype, asyncFunctionPrototype, arrayPrototype, stringPrototype,
            asyncGeneratorFunctionPrototype, asyncIteratorPrototype, asyncGeneratorPrototypeObject,
            numberPrototype, bigIntPrototype, booleanPrototype, symbolPrototype, datePrototype,
            regExpPrototype,
            errorPrototype,
            globalObject, promisePrototype, arrayBufferPrototype, typedArrayPrototype, dataViewPrototype,
        ] {
            realm.register(object)
        }
        realm.register(globalObjectScope)
        realm.register(globalScope)
        installIntrinsics()
    }

    // MARK: Allocation

    func makeObject(prototype: JSObject?, kind: JSObject.Kind = .ordinary) -> JSObject {
        let object = JSObject(prototype: prototype, kind: kind)
        realm.register(object)
        return object
    }

    func makeObject() -> JSObject { makeObject(prototype: objectPrototype) }

    func makeScope(parent: JSScope?) -> JSScope {
        let scope = JSScope(parent: parent)
        realm.register(scope)
        return scope
    }

    func makeArray(_ values: [JSValue] = []) -> JSObject {
        let array = makeObject(prototype: arrayPrototype, kind: .array)
        array.elements = values
        array.arrayLength = values.count
        return array
    }

    func makeError(_ type: String, _ message: String) -> JSObject {
        let error = makeObject(prototype: nativeErrorPrototypes[type] ?? errorPrototype, kind: .error)
        error.nativeError = JSObject.NativeError(rawValue: type)
        error.defineOwn("message", .hidden(.string(message)))
        return error
    }

    /// Breaks every reference cycle in the realm. The context cannot evaluate code afterwards, and
    /// values obtained from it lose their properties.
    func releaseObjectGraph() {
        realm.releaseReferences()
        nativeErrorPrototypes = [:]
        makeHostException = nil
        hostFunctions = [:]
        dynamicImportHandler = nil
        symbolRegistry = [:]
        discardJobs()
        evalFunction = nil
        throwTypeError = nil
        arrayValues = nil
        promiseConstructor = nil
    }

    // MARK: Entry points

    func parse(
        _ source: String,
        sourceName: String? = nil,
        sourceStart: JSSourcePosition? = nil,
        goal: JSParser.Goal = .script,
        strict: Bool = false,
        context: JSParser.EvalContext = JSParser.EvalContext()
    ) throws -> JSProgramNode {
        guard source.utf8.count <= limits.maximumSourceLength else {
            throw JSError.budgetExceeded("source is larger than maximumSourceLength")
        }
        let tokens = JSLexer(source: source, maximumTokens: limits.maximumTokens, isModule: goal == .module)
        let locations = sourceName.map {
            JSParseLocations(sourceStart ?? JSSourcePosition(address: $0), lexer: tokens)
        }
        do {
            let parser = JSParser(
                tokens: tokens,
                strict: strict,
                goal: goal,
                sourceName: sourceName,
                context: context
            )
            if sourceStack != nil { parser.sourcePositions = locations }
            let program = try parser.parseProgram()
            program.sourceName = sourceName
            return program
        } catch let failure as JSSyntaxFailure {
            guard let locations else { throw failure }
            throw locations.diagnostic(failure)
        }
    }

    /// Runs a script in the global scope. Uncaught exceptions surface as `JSThrow` or `JSError`.
    func run(_ program: JSProgramNode) throws -> JSValue {
        beginActivation()
        let savedStrict = strict
        strict = program.strict
        defer {
            activations -= 1
            strict = savedStrict
        }
        globalScope.dynamicImportReferrer = .script(program.sourceName)
        try instantiateGlobalDeclarations(of: program)
        if case .normal(let value) = try executeList(program.body, in: globalScope) {
            return value ?? .undefined
        }
        return .undefined
    }

    /// Calls a host-retained callback. The outermost invocation starts an execution
    /// budget while nested invocations deliberately retain the existing one.
    func invoke(_ function: JSObject, this receiver: JSValue, _ arguments: [JSValue]) throws -> JSValue {
        try withActivation { try call(.object(function), this: receiver, arguments) }
    }

    func withActivation<T>(_ body: () throws -> T) rethrows -> T {
        beginActivation()
        defer { activations -= 1 }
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
        if let exception = error as? JSHostException, let makeHostException {
            return .object(makeHostException(self, exception))
        }
        if let thrown = error as? JSThrow { return thrown.value }
        if let exception = error as? JSHostException { return hostExceptionValue(exception) }
        if let failure = error as? JSSyntaxFailure {
            return .object(makeError("SyntaxError", failure.message))
        }
        switch error as? JSError {
        case .syntax(let message): return .object(makeError("SyntaxError", message))
        case .reference(let message): return .object(makeError("ReferenceError", message))
        case .type(let message): return .object(makeError("TypeError", message))
        case .range(let message): return .object(makeError("RangeError", message))
        default: return nil
        }
    }

    private func beginActivation() {
        if activations == 0 {
            sourceStack?.unwinding = nil
            sourceStack?.lastException = nil
            stepsRemaining = limits.maximumSteps
            stackLimit = NativeStackLimit()
        }
        activations += 1
    }

    func checkStack() throws {
        guard stackLimit.hasSpace else { throw JSError.range("native stack nesting is too deep") }
    }

    func step() throws {
        try checkStack()
        guard stepsRemaining > 0 else { throw JSError.budgetExceeded("maximumSteps reached") }
        // Poll at bounded intervals to keep host synchronization off the hot path.
        if stepsRemaining & 255 == 0, interruptionRequested?() == true {
            throw JSError.budgetExceeded("execution interrupted")
        }
        stepsRemaining -= 1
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

    func enqueuePromiseResolveThenable(_ promise: JSObject, thenable: JSObject, then: JSObject) throws {
        try enqueueJob(.promiseResolveThenable(promise, thenable, then))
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

    private var pendingJobCount: Int { jobs.count - nextJobIndex }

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
                pendingJobs: pendingJobCount,
                uncaughtErrors: [],
                reachedJobLimit: false
            )
        }

        isPerformingMicrotaskCheckpoint = true
        beginActivation()
        defer {
            activations -= 1
            isPerformingMicrotaskCheckpoint = false
        }

        var jobsRun = 0
        var uncaughtErrors: [JSError] = []
        while jobsRun < limits.maximumJobsPerCheckpoint, let job = dequeueJob() {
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
        return JSJobCheckpoint(
            jobsRun: jobsRun,
            pendingJobs: pendingJobCount,
            uncaughtErrors: uncaughtErrors,
            reachedJobLimit: jobsRun == limits.maximumJobsPerCheckpoint && pendingJobCount > 0
        )
    }

    // MARK: Property access

    func prototype(of object: JSObject) -> JSObject? {
        guard object.usesIntrinsicPrototype else { return object.prototype }
        return object.callable == nil ? objectPrototype : functionPrototype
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

    func get(_ object: JSObject, _ key: JSPropertyKey, receiver: JSValue) throws -> JSValue {
        if let integerIndex = integerIndexedProperty(object, key) {
            guard case .index(let index) = integerIndex else { return .undefined }
            return try typedArrayGet(object, index: index)
        }
        var current: JSObject? = object
        while let holder = current {
            if let proxy = holder.proxy { return try get(proxy: proxy, key, receiver: receiver) }
            if let property = holder.ownProperty(key) {
                switch property.slot {
                case .data(let value): return value
                case .accessor(let getter, _):
                    guard let getter else { return .undefined }
                    return try call(.object(getter), this: receiver, [])
                case .host(let accessor): return realm.adopt(accessor.getter())
                }
            }
            current = prototype(of: holder)
        }
        return .undefined
    }

    /// `GetV`: reads a property of any value that is not `undefined` or `null`.
    func getValue(_ base: JSValue, _ key: String) throws -> JSValue {
        try getValue(base, JSPropertyKey.string(key))
    }

    func getValue(_ base: JSValue, _ key: JSPropertyKey) throws -> JSValue {
        switch base {
        case .object(let object): return try get(object, key, receiver: base)
        case .string(let text):
            if case .string(let name) = key {
                if name == "length" { return .number(Double(text.length)) }
                if let index = JSObject.arrayIndex(name), let unit = text.character(at: index) {
                    return .string(unit)
                }
            }
            return try get(stringPrototype, key, receiver: base)
        case .number: return try get(numberPrototype, key, receiver: base)
        case .bigInt: return try get(bigIntPrototype, key, receiver: base)
        case .boolean: return try get(booleanPrototype, key, receiver: base)
        case .symbol: return try get(symbolPrototype, key, receiver: base)
        case .undefined, .null:
            throw JSError.type("cannot read property '\(key)' of \(base.description)")
        }
    }

    func hasProperty(_ object: JSObject, _ key: String) throws -> Bool {
        try hasProperty(object, JSPropertyKey.string(key))
    }

    func hasProperty(_ object: JSObject, _ key: JSPropertyKey) throws -> Bool {
        if let integerIndex = integerIndexedProperty(object, key) {
            guard case .index(let index) = integerIndex else { return false }
            guard let view = object.typedArray else { return false }
            return !view.isDetached && index < view.length
        }
        var current: JSObject? = object
        while let holder = current {
            if let proxy = holder.proxy { return try hasProperty(proxy: proxy, key) }
            if holder.ownProperty(key) != nil { return true }
            current = prototype(of: holder)
        }
        return false
    }

    /// `OrdinarySet`. Returns false when the assignment is rejected.
    func set(_ object: JSObject, _ key: String, _ value: JSValue, receiver: JSValue) throws -> Bool {
        try set(object, JSPropertyKey.string(key), value, receiver: receiver)
    }

    func set(_ object: JSObject, _ key: JSPropertyKey, _ value: JSValue, receiver: JSValue) throws -> Bool {
        if let integerIndex = integerIndexedProperty(object, key), let view = object.typedArray {
            if case .object(let target) = receiver, target === object {
                let converted = try view.elementKind.convert(value, in: self)
                if case .index(let index) = integerIndex { try view.setElement(at: index, to: converted) }
                return true
            }
            guard case .index(let index) = integerIndex, !view.isDetached, index < view.length else {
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
            if let property = holder.ownProperty(key) {
                switch property.slot {
                case .accessor(_, let setter):
                    guard let setter else { return false }
                    _ = try call(.object(setter), this: receiver, [value])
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
        return try defineOwnProperty(target, key, .data(value))
    }

    /// Assigns a property and applies the strict mode rule for rejected assignments.
    func put(_ base: JSValue, _ key: String, _ value: JSValue) throws {
        try put(base, JSPropertyKey.string(key), value)
    }

    func put(_ base: JSValue, _ key: JSPropertyKey, _ value: JSValue) throws {
        let accepted: Bool
        switch base {
        case .object(let object): accepted = try set(object, key, value, receiver: base)
        case .undefined, .null: throw JSError.type("cannot set property '\(key)' of \(base.description)")
        default: accepted = try set(try toObject(base), key, value, receiver: base)
        }
        if !accepted, strict { throw JSError.type("cannot assign to read-only property '\(key)'") }
    }

    func deleteProperty(_ object: JSObject, _ key: String) throws -> Bool {
        try deleteProperty(object, JSPropertyKey.string(key))
    }

    func deleteProperty(_ object: JSObject, _ key: JSPropertyKey) throws -> Bool {
        if let integerIndex = integerIndexedProperty(object, key), let view = object.typedArray {
            guard case .index(let index) = integerIndex else { return true }
            return view.isDetached || index >= view.length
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
        function.defineOwn(
            "name",
            JSProperty(
                slot: .data(.string(prefix + key.functionName)),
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
        if case .accessor(let existingGetter, let existingSetter) = target.ownProperty(key)?.slot {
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

    func defineOwnProperty(_ object: JSObject, _ key: JSPropertyKey, _ descriptor: JSPropertyDescriptor)
        throws -> Bool
    {
        if let proxy = object.proxy { return try defineOwnProperty(proxy: proxy, key, descriptor) }
        if let integerIndex = integerIndexedProperty(object, key), let view = object.typedArray {
            guard case .index(let index) = integerIndex else { return false }
            guard !view.isDetached, index < view.length else { return false }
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
            object.defineOwn(key, Self.completePropertyDescriptor(descriptor))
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
        if object.kind == .string, case .string(let name) = key, object.storage[name] == nil { return true }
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

    func createDataProperty(_ object: JSObject, _ key: JSPropertyKey, _ value: JSValue) throws {
        guard try defineOwnProperty(object, key, .data(value)) else {
            throw JSError.type("cannot define property '\(key)'")
        }
    }

    // MARK: Type conversion

    static func toBoolean(_ value: JSValue) -> Bool {
        switch value {
        case .undefined, .null: false
        case .boolean(let value): value
        case .number(let value): !value.isNaN && value != 0
        case .bigInt(let value): value != .zero
        case .string(let value): !value.isEmpty
        case .object, .symbol: true
        }
    }

    func toPrimitive(_ value: JSValue, hint: JSPrimitiveHint = .none) throws -> JSValue {
        guard case .object(let object) = value else { return value }
        let exotic = try get(object, .symbol(symbols.toPrimitive))
        if !JSInterpreter.isNullish(exotic) {
            guard JSInterpreter.isCallable(exotic) else {
                throw JSError.type("Symbol.toPrimitive is not a function")
            }
            let name = hint == .string ? "string" : hint == .number ? "number" : "default"
            let result = try call(exotic, this: value, [.string(name)])
            if case .object = result { throw JSError.type("cannot convert an object to a primitive value") }
            return result
        }
        return try ordinaryToPrimitive(object, hint: hint)
    }

    func ordinaryToPrimitive(_ object: JSObject, hint: JSPrimitiveHint) throws -> JSValue {
        for name in hint == .string ? ["toString", "valueOf"] : ["valueOf", "toString"] {
            let method = try get(object, name)
            guard JSInterpreter.isCallable(method) else { continue }
            let result = try call(method, this: .object(object), [])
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
        case .string(let value): return JSNumber.parse(value.text)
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
        case .bigInt(let integer): return JSString(try bigIntString(integer))
        case .string(let value): return value
        case .object: return try toJSString(try toPrimitive(value, hint: .string))
        case .symbol: throw JSError.type("cannot convert a Symbol to a string")
        default: return JSString(value.description)
        }
    }

    func toPropertyKey(_ value: JSValue) throws -> JSPropertyKey {
        switch value {
        case .string(let value): return .string(value)
        case .symbol(let symbol): return .symbol(symbol)
        case .number(let value):
            // Small non-negative integers are the common case for element access.
            if value >= 0, value < 1e15, value.rounded(.down) == value { return .string(String(Int(value))) }
            return .string(JSNumber.string(from: value))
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

    func toInt32(_ value: JSValue) throws -> Int32 { JSNumber.toInt32(try toNumber(value)) }
    func toUint32(_ value: JSValue) throws -> UInt32 { JSNumber.toUint32(try toNumber(value)) }

    func toIntegerOrInfinity(_ value: JSValue) throws -> Double {
        JSNumber.toIntegerOrInfinity(try toNumber(value))
    }

    /// `ToLength`, clamped to 2^53 - 1.
    func toLength(_ value: JSValue) throws -> Double {
        min(max(try toIntegerOrInfinity(value), 0), 9_007_199_254_740_991)
    }

    func lengthOfArrayLike(_ object: JSObject) throws -> Double {
        if object.kind == .array { return Double(object.arrayLength) }
        return try toLength(try get(object, "length"))
    }

    /// Resolves a relative index argument, such as the bounds given to `slice`, against `length`.
    func relativeIndex(_ value: JSValue, length: Double, fallback: Double) throws -> Double {
        if case .undefined = value { return fallback }
        let relative = try toIntegerOrInfinity(value)
        return relative < 0 ? max(length + relative, 0) : min(relative, length)
    }

    static func isCallable(_ value: JSValue) -> Bool {
        if case .object(let object) = value { return object.callable != nil }
        return false
    }

    static func isConstructor(_ object: JSObject) -> Bool {
        switch object.callable {
        case .user(let node, _):
            return node.kind != .normal || node.isOrdinaryConstructor
        case .builtin(_, let constructs, _): return constructs
        case .bound(let target, _, _): return isConstructor(target)
        case .proxy(let constructs): return constructs
        case .native, .host: return true
        case nil: return false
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
        case .object(let object): object.callable == nil ? "object" : "function"
        }
    }

    // MARK: Comparison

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
            return try stringToBigInt(text.text) == .integer(n)
        case (.bigInt(let n), .number(let x)), (.number(let x), .bigInt(let n)):
            return (try? JSBigInt(x)) == n
        case (.boolean, _): return try isLooselyEqual(.number(try toNumber(left)), right)
        case (_, .boolean): return try isLooselyEqual(left, .number(try toNumber(right)))
        case (.object, .number), (.object, .bigInt), (.object, .string), (.object, .symbol):
            return try isLooselyEqual(try toPrimitive(left), right)
        case (.number, .object), (.bigInt, .object), (.string, .object), (.symbol, .object):
            return try isLooselyEqual(left, try toPrimitive(right))
        default: return JSInterpreter.isStrictlyEqual(left, right)
        }
    }

    /// `IsLessThan` on primitive values. NaN and malformed integer strings are unordered.
    /// For mixed numerics, round the Number toward the appropriate integer boundary
    /// to preserve strict ordering without ever rounding the BigInt.
    func isLessThan(_ left: JSValue, _ right: JSValue) throws -> Bool? {
        switch (left, right) {
        case (.string(let a), .string(let b)): return a.utf16.lexicographicallyPrecedes(b.utf16)
        case (.bigInt(let a), .bigInt(let b)): return a < b
        case (.bigInt(let a), .string(let text)):
            return try stringToBigInt(text.text).map { .integer(a) < $0 }
        case (.string(let text), .bigInt(let b)):
            return try stringToBigInt(text.text).map { $0 < .integer(b) }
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
        guard constructor.callable != nil else {
            throw JSError.type("the right-hand side of 'instanceof' is not callable")
        }
        return try ordinaryHasInstance(constructor, value)
    }

    func ordinaryHasInstance(_ constructor: JSObject, _ value: JSValue) throws -> Bool {
        guard constructor.callable != nil else { return false }
        if case .bound(let target, _, _) = constructor.callable {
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

    func applyBinary(_ operation: String, _ left: JSValue, _ right: JSValue) throws -> JSValue {
        switch operation {
        case "+":
            let a = try toPrimitive(left)
            let b = try toPrimitive(right)
            if case .string(let text) = a { return try concatenate(text, try toJSString(b)) }
            if case .string(let text) = b { return try concatenate(try toJSString(a), text) }
            return try applyNumeric(operation, a, b)
        case "==": return .boolean(try isLooselyEqual(left, right))
        case "!=": return .boolean(!(try isLooselyEqual(left, right)))
        case "===": return .boolean(JSInterpreter.isStrictlyEqual(left, right))
        case "!==": return .boolean(!JSInterpreter.isStrictlyEqual(left, right))
        case "<", ">", "<=", ">=":
            let a = try toPrimitive(left, hint: .number)
            let b = try toPrimitive(right, hint: .number)
            switch operation {
            case "<": return .boolean(try isLessThan(a, b) ?? false)
            case ">": return .boolean(try isLessThan(b, a) ?? false)
            case "<=": return .boolean(try isLessThan(b, a).map { !$0 } ?? false)
            default: return .boolean(try isLessThan(a, b).map { !$0 } ?? false)
            }
        case "instanceof": return .boolean(try instanceOf(left, right))
        case "in":
            guard case .object(let object) = right else {
                throw JSError.type("the right-hand side of 'in' is not an object")
            }
            return .boolean(try hasProperty(object, try toPropertyKey(left)))
        default: return try applyNumeric(operation, left, right)
        }
    }

    private func applyNumeric(_ operation: String, _ left: JSValue, _ right: JSValue) throws -> JSValue {
        let a = try toNumeric(left)
        let b = try toNumeric(right)
        if case .bigInt(let x) = a, case .bigInt(let y) = b {
            return .bigInt(try applyBigInt(operation, x, y))
        }
        guard case .number(let x) = a, case .number(let y) = b else {
            throw JSError.type("cannot mix BigInt and Number")
        }
        switch operation {
        case "+": return .number(x + y)
        case "-": return .number(x - y)
        case "*": return .number(x * y)
        case "/": return .number(x / y)
        case "%": return .number(x.truncatingRemainder(dividingBy: y))
        case "**": return .number(JSNumber.power(x, y))
        case "&": return .number(Double(JSNumber.toInt32(x) & JSNumber.toInt32(y)))
        case "|": return .number(Double(JSNumber.toInt32(x) | JSNumber.toInt32(y)))
        case "^": return .number(Double(JSNumber.toInt32(x) ^ JSNumber.toInt32(y)))
        case "<<": return .number(Double(JSNumber.toInt32(x) << (JSNumber.toUint32(y) & 31)))
        case ">>": return .number(Double(JSNumber.toInt32(x) >> (JSNumber.toUint32(y) & 31)))
        case ">>>": return .number(Double(JSNumber.toUint32(x) >> (JSNumber.toUint32(y) & 31)))
        default: throw JSError.syntax("unsupported binary operator '\(operation)'")
        }
    }

    // MARK: Calls

    func call(_ function: JSValue, this: JSValue, _ arguments: [JSValue]) throws -> JSValue {
        try checkStack()
        guard case .object(let object) = function, let callable = object.callable else {
            throw JSError.type("value is not a function")
        }
        if case .proxy = callable, let proxy = object.proxy {
            return try call(proxy: proxy, this: this, arguments)
        }
        if case .user(let node, let closure) = callable {
            guard node.kind == .normal else {
                throw JSError.type("a class constructor cannot be invoked without 'new'")
            }
            return try callUser(node, closure: closure, function: object, this: this, arguments)
        }
        return try callNative(callable, this: this, arguments)
    }

    private func callNative(_ callable: JSCallable, this: JSValue, _ arguments: [JSValue]) throws -> JSValue {
        switch callable {
        case .native(let body):
            return try callHost(body, arguments: arguments)
        case .host(let name):
            guard let body = hostFunctions[name] else {
                throw JSError.reference("host function '\(name)' is unavailable")
            }
            return try callHost(body, arguments: arguments)
        case .builtin(let body, _, _): return try body(self, this, arguments, nil)
        case .bound(let target, let boundThis, let boundArguments):
            return try call(.object(target), this: boundThis, boundArguments + arguments)
        case .user, .proxy: return .undefined
        }
    }

    private func hostExceptionValue(_ exception: JSHostException) -> JSValue {
        if let makeHostException { return .object(makeHostException(self, exception)) }
        let error = makeError("Error", exception.message)
        error.defineOwn("name", .hidden(.string(exception.name)))
        return .object(error)
    }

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

    func construct(_ constructor: JSObject, _ arguments: [JSValue], newTarget: JSObject? = nil) throws
        -> JSValue
    {
        try checkStack()
        let target = newTarget ?? constructor
        if case .proxy(true) = constructor.callable, let proxy = constructor.proxy {
            return try construct(proxy: proxy, arguments, newTarget: target)
        }
        switch constructor.callable {
        case .user(let node, let closure) where JSInterpreter.isConstructor(constructor):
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
                    return result
                }
                let (result, scope) = try runUser(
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
                return this
            }
            let object = makeObject(prototype: try self.prototype(forNew: target, default: objectPrototype))
            try initializeInstance(object, of: constructor)
            let (result, _) = try runUser(
                node,
                closure: closure,
                function: constructor,
                this: .object(object),
                arguments,
                newTarget: target
            )
            if case .object = result { return result }
            return .object(object)
        case .builtin(let body, constructs: true, _):
            return try body(self, .undefined, arguments, target)
        case .bound(let boundTarget, _, let boundArguments):
            return try construct(
                boundTarget,
                boundArguments + arguments,
                newTarget: target === constructor ? boundTarget : target
            )
        case .native, .host: return try call(.object(constructor), this: .undefined, arguments)
        default: throw JSError.type("value is not a constructor")
        }
    }

    /// The prototype for an object created by an intrinsic constructor.
    func prototype(forNew newTarget: JSObject?, default fallback: JSObject) throws -> JSObject {
        guard let newTarget else { return fallback }
        if case .object(let prototype) = try get(newTarget, "prototype") { return prototype }
        try requireRealm(of: newTarget)
        return fallback
    }

    /// `GetFunctionRealm` fails for a revoked proxy, which has no realm to take a default from.
    func requireRealm(of function: JSObject) throws {
        if let proxy = function.proxy, proxy.target == nil {
            throw JSError.type("cannot construct with a revoked proxy")
        }
    }

    func functionPrototype(for node: JSFunctionNode) -> JSObject {
        if node.isGenerator {
            return node.isAsync ? asyncGeneratorFunctionPrototype : generatorFunctionPrototype
        }
        return node.isAsync ? asyncFunctionPrototype : functionPrototype
    }

    func makeFunction(_ node: JSFunctionNode, scope: JSScope) -> JSObject {
        let function = makeObject(prototype: functionPrototype(for: node), kind: .function)
        var closure = scope
        if node.bindsOwnName, let name = node.name {
            closure = makeScope(parent: scope)
            closure.bindings[name] = JSScope.Binding(
                value: .object(function),
                mutable: false,
                throwsOnAssignment: false
            )
        }
        function.callable = .user(node, closure)
        function.defineOwn(
            "length",
            JSProperty(
                slot: .data(.number(Double(node.formals == nil ? node.parameters.count : node.length))),
                writable: false,
                enumerable: false
            )
        )
        function.defineOwn(
            "name",
            JSProperty(
                slot: .data(.string(node.name ?? node.inferredName ?? "")),
                writable: false,
                enumerable: false
            )
        )
        if node.isOrdinaryConstructor || node.isGenerator {
            let prototype = makeObject(
                prototype: node.isGenerator ? generatorPrototype(isAsync: node.isAsync) : objectPrototype
            )
            // Generator iterators inherit their constructor from %GeneratorPrototype%.
            // An own constructor here would keep the function and its closure alive.
            if !node.isGenerator { prototype.defineOwn("constructor", .hidden(.object(function))) }
            function.defineOwn(
                "prototype",
                JSProperty(slot: .data(.object(prototype)), enumerable: false, configurable: false)
            )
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
            return .object(
                try startAsyncUser(node, closure: closure, function: function, this: this, arguments)
            )
        }
        return try runUser(node, closure: closure, function: function, this: this, arguments, newTarget: nil)
            .0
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
        let capability = newPromiseCapability()
        guard callDepth < limits.maximumCallDepth else {
            try rejectPromise(
                capability.promise,
                reason: .object(makeError("RangeError", "maximumCallDepth reached"))
            )
            return capability.promise
        }
        callDepth += 1
        sourceStack?.push(node.name ?? node.inferredName)
        let savedStrict = strict
        defer {
            sourceStack?.pop()
            callDepth -= 1
            strict = savedStrict
        }

        strict = node.strict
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
    /// The second result is the function environment, which holds the final `this` value.
    func runUser(
        _ node: JSFunctionNode,
        closure: JSScope,
        function: JSObject,
        this: JSValue?,
        _ arguments: [JSValue],
        newTarget: JSObject?
    ) throws -> (JSValue, JSScope) {
        guard callDepth < limits.maximumCallDepth else { throw JSError.range("maximumCallDepth reached") }
        callDepth += 1
        sourceStack?.push(node.name ?? node.inferredName)
        let savedStrict = strict
        defer {
            sourceStack?.pop()
            callDepth -= 1
            strict = savedStrict
        }

        strict = node.strict
        let environments = try prepareUser(
            node,
            closure: closure,
            function: function,
            this: this,
            arguments,
            newTarget: newTarget
        )

        // EvaluateGeneratorBody instantiates parameters before creating the iterator.
        // Only the statements wait until the first next().
        if node.isGenerator {
            let iterator = try makeGenerator(node, function: function, scope: environments.body)
            return (.object(iterator), environments.function)
        }
        if case .returned(let value) = try executeList(node.body, in: environments.body) {
            return (value, environments.function)
        }
        return (.undefined, environments.function)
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
        let functionScope = makeScope(parent: closure)
        // Parameter initializers and direct eval also use the defining script or module.
        functionScope.dynamicImportReferrer = node.dynamicImportReferrer
        var scope = functionScope
        scope.isVarScope = true
        if !node.isArrow {
            scope.function = function
            scope.newTarget = newTarget
            switch this {
            case nil: scope.awaitsSuper = true
            case .undefined?, .null?: scope.thisValue = node.strict ? this : .object(globalObject)
            case .object?: scope.thisValue = this
            case .some(let value): scope.thisValue = node.strict ? value : .object(try toObject(value))
            }
        }

        // The environment of the parameters. With parameter expressions in non-strict code it is nested
        // in the function environment, which then only receives variables declared by `eval`.
        if node.formals == nil {
            for (index, parameter) in node.parameters.enumerated() {
                scope.declare(parameter, arguments.at(index))
            }
        } else {
            if !node.strict { scope = makeScope(parent: scope) }
            // Parameters are in their temporal dead zone until their own initializer has run.
            for name in node.parameters {
                scope.bindings[name] = JSScope.Binding(value: .undefined, initialized: false)
            }
        }
        if node.usesArguments, !node.isArrow, !node.parameters.contains("arguments") {
            let object = makeObject(prototype: objectPrototype, kind: .arguments)
            for (index, value) in arguments.enumerated() {
                object.defineOwn(String(index), JSProperty(slot: .data(value)))
            }
            object.defineOwn("length", .hidden(.number(Double(arguments.count))))
            if let arrayValues {
                object.defineOwn(.symbol(symbols.iterator), .hidden(.object(arrayValues)))
            }
            if node.strict || node.formals != nil {
                object.defineOwn(
                    "callee",
                    JSProperty(
                        slot: .accessor(getter: throwTypeError, setter: throwTypeError),
                        writable: false,
                        enumerable: false,
                        configurable: false
                    )
                )
            } else {
                object.defineOwn("callee", .hidden(.object(function)))
                object.parameterScope = scope
                // A repeated name mirrors only its last parameter, even if that argument was omitted.
                var mapped: Set<JSString> = []
                for index in node.parameters.indices.reversed() {
                    let name = node.parameters[index]
                    if mapped.insert(JSString(name)).inserted, index < arguments.count {
                        object.mappedParameters[String(index)] = name
                    }
                }
            }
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
            bodyScope.isVarScope = true
            for name in node.varNames {
                bodyScope.declare(name, scope.bindings[name]?.value ?? .undefined)
            }
        } else {
            for name in node.varNames where scope.bindings[name] == nil { scope.declare(name, .undefined) }
        }
        instantiate(node.declarations, in: bodyScope)
        return (bodyScope, functionScope)
    }

    // MARK: Declarations

    func instantiate(_ declarations: JSDeclarations, in scope: JSScope) {
        for lexical in declarations.lexicals {
            scope.bindings[lexical.name] = JSScope.Binding(
                value: .undefined,
                initialized: false,
                mutable: !lexical.isConstant,
                lexical: true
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
        for lexical in program.declarations.lexicals {
            globalScope.bindings[lexical.name] = JSScope.Binding(
                value: .undefined,
                initialized: false,
                mutable: !lexical.isConstant
            )
        }
        for node in program.declarations.functions {
            guard let name = node.name else { continue }
            createGlobalFunctionBinding(name, makeFunction(node, scope: globalScope), deletable: false)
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
    private func createGlobalFunctionBinding(_ name: String, _ function: JSObject, deletable: Bool) {
        if let existing = globalObject.ownProperty(name), !existing.configurable {
            // A non-configurable global keeps its attributes and takes the new function as its value.
            var updated = existing
            updated.slot = .data(.object(function))
            globalObject.defineOwn(name, updated)
        } else {
            globalObject.defineOwn(name, JSProperty(slot: .data(.object(function)), configurable: deletable))
        }
    }

    // MARK: Identifier resolution

    /// Finds the scope that binds `name`, or nil when the reference is unresolvable.
    func lookup(_ name: String, in scope: JSScope) throws -> JSScope? {
        try resolve(name, in: scope) { holder, _ in holder }
    }

    /// Immediate reads can consume a declarative binding here. References that survive
    /// script execution retain only the scope and read its current binding later.
    private func resolve<Result>(
        _ name: String,
        in scope: JSScope,
        found: (JSScope, JSScope.Binding?) throws -> Result
    ) throws -> Result? {
        var current: JSScope? = scope
        while let candidate = current {
            if let object = candidate.object {
                if try hasProperty(object, name), try !isUnscopable(name, in: candidate, object) {
                    return try found(candidate, nil)
                }
            } else if let binding = candidate.bindings[name] {
                return try found(candidate, binding)
            }
            current = candidate.parent
        }
        return nil
    }

    /// Whether the `Symbol.unscopables` object of a `with` target hides `name`.
    private func isUnscopable(_ name: String, in scope: JSScope, _ object: JSObject) throws -> Bool {
        guard scope.isWith, case .object(let blocked) = try get(object, .symbol(symbols.unscopables)) else {
            return false
        }
        return JSInterpreter.toBoolean(try get(blocked, name))
    }

    func readBinding(_ name: String, in holder: JSScope) throws -> JSValue {
        if let object = holder.object {
            // An unscopables getter can delete the property after HasBinding. A `with` target is
            // asked again, which a proxy observes.
            if holder.isWith || strict, try !hasProperty(object, name) {
                guard !strict else { throw JSError.reference("'\(name)' is not defined") }
                return .undefined
            }
            return try get(object, name)
        }
        guard let binding = holder.bindings[name] else { return .undefined }
        return try readDeclarativeBinding(name, binding)
    }

    private func readDeclarativeBinding(_ name: String, _ binding: JSScope.Binding) throws -> JSValue {
        if let imported = binding.imported { return try readBinding(imported.name, in: imported.scope) }
        guard binding.initialized else {
            throw JSError.reference("cannot access '\(name)' before initialization")
        }
        return binding.value
    }

    func readIdentifier(_ name: String, in scope: JSScope) throws -> JSValue {
        let value = try resolve(name, in: scope) { holder, binding in
            if let binding { return try readDeclarativeBinding(name, binding) }
            return try readBinding(name, in: holder)
        }
        guard let value else { throw JSError.reference("'\(name)' is not defined") }
        return value
    }

    /// `PutValue` for an identifier reference that was resolved to `holder` before its value was computed.
    func writeBinding(_ name: String, _ value: JSValue, in holder: JSScope?) throws {
        guard let holder else {
            guard !strict else { throw JSError.reference("'\(name)' is not defined") }
            _ = try set(globalObject, name, value, receiver: .object(globalObject))
            return
        }
        if let object = holder.object {
            // In strict code the binding must still exist when the assignment happens.
            if holder.isWith || strict, try !hasProperty(object, name), strict {
                throw JSError.reference("'\(name)' is not defined")
            }
            let accepted = try set(object, name, value, receiver: .object(object))
            if !accepted, strict { throw JSError.type("cannot assign to read-only property '\(name)'") }
            return
        }
        guard let binding = holder.bindings[name] else { return }
        guard binding.initialized else {
            throw JSError.reference("cannot access '\(name)' before initialization")
        }
        guard binding.mutable else {
            if binding.throwsOnAssignment || strict {
                throw JSError.type("assignment to constant variable '\(name)'")
            }
            return
        }
        holder.bindings[name]?.value = value
    }

    func thisValue(in scope: JSScope) throws -> JSValue {
        var current: JSScope? = scope
        while let candidate = current {
            if let value = candidate.thisValue { return value }
            if candidate.awaitsSuper {
                throw JSError.reference("'super' must be called before 'this' is used")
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

    func dynamicImportReferrer(in scope: JSScope) -> JSDynamicImportReferrer {
        var current: JSScope? = scope
        while let candidate = current {
            if let referrer = candidate.dynamicImportReferrer { return referrer }
            current = candidate.parent
        }
        return .script(nil)
    }

    func varScope(of scope: JSScope) -> JSScope {
        var current = scope
        while !current.isVarScope, let parent = current.parent { current = parent }
        return current
    }

    // MARK: Eval

    /// `PerformEval`. `callerScope` is set for a direct call.
    func performEval(_ argument: JSValue, callerScope: JSScope?) throws -> JSValue {
        guard case .string(let source) = argument else { return argument }
        let isDirect = callerScope != nil
        let program: JSProgramNode
        do {
            var context = JSParser.EvalContext()
            if let callerScope { context.dynamicImportReferrer = dynamicImportReferrer(in: callerScope) }
            if let callerScope, let function = functionScope(of: callerScope)?.function {
                context.allowsNewTarget = true
                context.allowsSuperProperty = function.homeObject != nil
                if case .user(let node, _) = function.callable {
                    context.allowsSuperCall = node.kind == .derivedConstructor
                    context.forbidsArguments = node.forbidsArguments
                }
            }
            var enclosing = callerScope
            while let scope = enclosing {
                if let names = scope.privateNames { context.privateNames.formUnion(names.keys) }
                enclosing = scope.parent
            }
            program = try parse(source.text, strict: isDirect && strict, context: context)
        } catch let failure as JSSyntaxFailure {
            throw JSThrow(value: .object(makeError("SyntaxError", failure.message)))
        }
        let outer = callerScope ?? globalScope
        let scope = makeScope(parent: outer)
        let variables: JSScope
        if program.strict {
            scope.isVarScope = true
            variables = scope
        } else {
            variables = varScope(of: outer)
        }
        // `EvalDeclarationInstantiation`.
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
            if let name = declared.first(where: { variables.bindings[$0]?.lexical == true }) {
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
        instantiate(JSDeclarations(lexicals: program.declarations.lexicals), in: scope)
        for node in program.declarations.functions {
            guard let name = node.name else { continue }
            let function = makeFunction(node, scope: scope)
            if isGlobal {
                createGlobalFunctionBinding(name, function, deletable: true)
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
}
