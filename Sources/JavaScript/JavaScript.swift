import Foundation
import Synchronization

/// A value produced by the embedded ECMAScript interpreter.
///
/// Objects use identity semantics. A value returned from `JSContext.evaluate(_:)`
/// remains connected to its object graph until the owning context is invalidated.
public enum JSValue: CustomStringConvertible {
    case undefined
    case null
    case boolean(Bool)
    case number(Double)
    case bigInt(JSBigInt)
    case string(JSString)
    case object(JSObject)
    case symbol(JSSymbol)

    public static func string(_ text: String) -> Self { .string(JSString(text)) }

    package var isTruthy: Bool { JSInterpreter.toBoolean(self) }
    package var isCallable: Bool { JSInterpreter.isCallable(self) }

    public var description: String {
        switch self {
        case .undefined: return "undefined"
        case .null: return "null"
        case .boolean(let value): return value ? "true" : "false"
        case .number(let value): return JSNumber.string(from: value)
        case .bigInt(let value): return value.description
        case .string(let value): return value.text
        case .object(let object): return object.description
        case .symbol(let symbol): return symbol.description
        }
    }
}

/// A callable object retained by one JavaScript realm.
///
/// Callbacks are intentionally not `Sendable`. A host must invoke one on the
/// same serialized execution path as the context that created it.
public struct JSCallback: Hashable {
    fileprivate let function: JSObject

    public static func == (left: JSCallback, right: JSCallback) -> Bool {
        left.function === right.function
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(function))
    }
}

/// Controls ARM64 JIT compilation of hot JavaScript bytecode.
public enum JSJITMode: String, Sendable, Equatable {
    /// Adaptive Tier-1 baseline JIT and Tier-2 optimizing JIT for hot functions.
    case auto
    /// Disable all JIT compilation (bytecode interpreter only).
    case off
    /// Force Tier-1 baseline JIT compilation on first call without eligibility filtering.
    case force
    /// Tier-1 baseline JIT only (disables Tier-2 optimizing compilation).
    case baseline
    /// Backwards-compatible alias for `.auto` (Tier-1 baseline and Tier-2 optimizing JIT).
    case tier2

    private static let configured = Mutex<JSJITMode?>(nil)

    /// Parses a JIT mode string (`auto`, `off`, `force`, `baseline`, or `tier2`), falling back to `.auto`.
    static func parse(_ raw: String?) -> JSJITMode {
        guard
            let normalized = raw?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
        else { return .auto }
        return JSJITMode(rawValue: normalized) ?? .auto
    }

    /// Reads `BROWSER_JS_JIT` (`auto`, `off`, `force`, `baseline`, or `tier2`), falling back to `.auto`.
    public static var defaultFromEnvironment: JSJITMode {
        parse(ProcessInfo.processInfo.environment["BROWSER_JS_JIT"])
    }

    /// The default mode used when `JSExecutionLimits` does not specify one explicitly.
    /// Prefers any launch-time override from `setDefault(_:)`, then `BROWSER_JS_JIT`, then `.auto`.
    public static var `default`: JSJITMode {
        configured.withLock { $0 } ?? defaultFromEnvironment
    }

    /// Sets (or clears with `nil`) the process-wide launch default.
    public static func setDefault(_ mode: JSJITMode?) {
        configured.withLock { $0 = mode }
    }
}

/// Optional host quotas. By default counters range over the full Int domain,
/// so only native stack and representation constraints apply.
public struct JSExecutionLimits: Sendable, Equatable {
    public var maximumSourceLength: Int
    public var maximumTokens: Int
    public var maximumSteps: Int
    public var maximumCallDepth: Int
    /// The largest number of queued language jobs retained by one context.
    public var maximumQueuedJobs: Int
    /// The largest number of language jobs one host checkpoint may execute.
    public var maximumJobsPerCheckpoint: Int
    /// Controls ARM64 JIT compilation for contexts created with these limits.
    public var jitMode: JSJITMode

    public init(
        maximumSourceLength: Int = .max,
        maximumTokens: Int = .max,
        maximumSteps: Int = .max,
        maximumCallDepth: Int = .max,
        maximumQueuedJobs: Int = .max,
        maximumJobsPerCheckpoint: Int = .max,
        jitMode: JSJITMode = .default
    ) {
        self.maximumSourceLength = maximumSourceLength
        self.maximumTokens = maximumTokens
        self.maximumSteps = maximumSteps
        self.maximumCallDepth = maximumCallDepth
        self.maximumQueuedJobs = maximumQueuedJobs
        self.maximumJobsPerCheckpoint = maximumJobsPerCheckpoint
        self.jitMode = jitMode
    }
}

/// A named exception thrown by a host binding and materialized in the calling realm.
package struct JSHostException: Error {
    package let name: String
    package let message: String

    package init(_ name: String, _ message: String) {
        self.name = name
        self.message = message
    }
}

/// A host can represent another global's exception type without sharing objects
/// between interpreters or consulting a script-replaceable constructor.
package struct JSHostExceptionType {
    package let constructor: JSObject
    fileprivate let prototype: JSObject
    fileprivate let initialize: (JSObject, JSHostException) -> Void
    package let error: (JSHostException) -> any Error
}

public enum JSError: Error, Equatable, CustomStringConvertible, Sendable {
    case syntax(String)
    case reference(String)
    case type(String)
    case range(String)
    case budgetExceeded(String)
    case host(String)

    public var description: String {
        switch self {
        case .syntax(let message): "SyntaxError: \(message)"
        case .reference(let message): "ReferenceError: \(message)"
        case .type(let message): "TypeError: \(message)"
        case .range(let message): "RangeError: \(message)"
        case .budgetExceeded(let message): "Execution limit exceeded: \(message)"
        case .host(let message): "HostError: \(message)"
        }
    }
}

/// The observable outcome of one host-directed microtask checkpoint.
///
/// A checkpoint is bounded and never discards queued work. An uncaught host
/// callback error is recorded here and does not prevent later jobs from
/// running. A job-limit or execution-budget boundary leaves remaining jobs
/// queued for a later checkpoint.
public struct JSJobCheckpoint: Sendable, Equatable {
    public let jobsRun: Int
    public let pendingJobs: Int
    public let uncaughtErrors: [JSError]
    public let reachedJobLimit: Bool

    public init(jobsRun: Int, pendingJobs: Int, uncaughtErrors: [JSError], reachedJobLimit: Bool) {
        self.jobsRun = jobsRun
        self.pendingJobs = pendingJobs
        self.uncaughtErrors = uncaughtErrors
        self.reachedJobLimit = reachedJobLimit
    }
}

/// A native Promise capability retained for one host operation.
///
/// It may only be settled through the context that created it. The handle is
/// deliberately non-Sendable because it contains JavaScript values.
package struct JSHostPromise {
    // The promise's realm identifies its owner without retaining the context
    // through a capability stored on one of the realm's host objects.
    fileprivate let capability: JSPromiseCapability

    /// The realm-owned Promise value returned to JavaScript.
    package var value: JSValue { .object(capability.promise) }
}

extension JSReferenceGraph {
    package mutating func visit(_ promise: JSHostPromise?) {
        visit(record: promise?.capability)
    }
}

/// Keep a thrown script value outside the potentially shared Swift error box.
/// Each stored copy then contributes exactly one reference to the graph.
package enum JSStoredError {
    case thrown(JSValue)
    case native(any Error)

    package init(_ error: any Error) {
        if let thrown = error as? JSThrow {
            self = .thrown(thrown.value)
        } else {
            self = .native(error)
        }
    }

    package var error: any Error {
        switch self {
        case .thrown(let value): JSThrow(value: value)
        case .native(let error): error
        }
    }

    package func visitReferences(_ graph: inout JSReferenceGraph) {
        if case .thrown(let value) = self { graph.visit(value) }
    }
}

/// A small, independent ECMAScript interpreter.
///
/// This type contains no DOM implementation. Browser-facing code installs a
/// narrow set of host functions with `setHostFunction(_:body:)`.
public final class JSContext {
    let limits: JSExecutionLimits
    let interpreter: JSInterpreter
    private var invalidated = false
    package weak var hostObjectCache: (any JSHostObjectCache)?
    var hostClonePrototypes: [ObjectIdentifier: (any JSImmutableClone) -> JSObject?] = [:]

    public init(limits: JSExecutionLimits = .init()) {
        self.limits = limits
        self.interpreter = JSInterpreter(limits: limits)
    }

    /// Embedders that only need exception classes can avoid evaluating any
    /// script to describe a thrown value at the host boundary.
    package convenience init(limits: JSExecutionLimits, redactThrownValues: Bool) {
        self.init(limits: limits)
        interpreter.redactThrownValues = redactThrownValues
    }

    /// Host receivers belong to the context that created them, even after
    /// script changes their prototype or passes them to another context.
    package func hostState(of object: JSObject) -> AnyObject? {
        guard !invalidated, object.realm === interpreter.realm else { return nil }
        return object.hostState
    }

    /// Evaluates a script using the context's persistent global scope.
    @discardableResult
    public func evaluate(_ source: String) throws -> JSValue {
        try evaluate(source, sourceName: nil)
    }

    @discardableResult
    package func evaluate(
        _ source: String,
        sourceName: String?,
        sourceStart: JSSourcePosition? = nil,
        hostDefined: Int? = nil,
        wantsValue: Bool = true
    ) throws -> JSValue {
        try perform {
            var context = JSParser.EvalContext()
            context.dynamicImportReferrer = .script(sourceName, hostDefined: hostDefined)
            return try interpreter.run(
                try interpreter.parse(
                    source,
                    sourceName: sourceName,
                    sourceStart: sourceStart,
                    context: context
                ),
                wantsValue: wantsValue
            )
        }
    }

    /// Evaluates a standalone module with bindings isolated from the global script environment.
    /// Returns a Promise when the body contains top-level await.
    @discardableResult
    package func evaluateModule(_ source: String, sourceName: String, importMeta: JSObject) throws -> JSValue
    {
        let record = try parseModule(source, sourceName: sourceName, importMeta: importMeta)
        guard record.requestedSpecifiers.isEmpty, record.exports.isEmpty else {
            throw JSError.syntax("module linking is required for imports and exports")
        }
        let graph = try makeModuleGraph(records: [sourceName: record]) { _, request in request }
        return try graph.evaluate(sourceName)
    }

    /// Parses module source without linking or evaluation. The host resolves `requestedModules`.
    package func parseModule(
        _ source: String,
        sourceName: String,
        sourceStart: JSSourcePosition? = nil,
        importMeta: JSObject
    ) throws
        -> JSModuleRecord
    {
        try perform {
            guard importMeta.realm == nil || importMeta.realm === interpreter.realm else {
                throw JSError.type("import metadata belongs to a different context")
            }
            interpreter.realm.adopt(.object(importMeta))
            let program = try interpreter.parse(
                source,
                sourceName: sourceName,
                sourceStart: sourceStart,
                goal: .module
            )
            return JSModuleRecord(
                program: program,
                imports: program.moduleImports,
                exports: program.moduleExports,
                importMeta: importMeta,
                context: self
            )
        }
    }

    package func parseJSONModule(_ source: String) throws -> JSModuleRecord {
        JSModuleRecord(defaultExport: try parseJSON(source), context: self)
    }

    /// Convenience for hosts that load only JavaScript.
    package func makeModuleGraph(
        records: [String: JSModuleRecord],
        resolve: @escaping (String, String) throws -> String
    ) throws -> JSModuleGraph {
        let keyed = Dictionary(uniqueKeysWithValues: records.map { (JSModuleKey($0.key), $0.value) })
        return try makeModuleGraph(records: keyed) { importer, request in
            try JSModuleKey(resolve(importer, request.javaScriptSpecifier()))
        }
    }

    package func makeModuleGraph(
        records: [JSModuleKey: JSModuleRecord],
        resolve: @escaping (String, JSModuleRequest) throws -> JSModuleKey
    ) throws -> JSModuleGraph {
        try requireLive()
        return JSModuleGraph(context: self, records: records, resolve: resolve)
    }

    func performModuleOperation<Result>(_ operation: () throws -> Result) throws -> Result {
        try perform {
            try interpreter.withActivation {
                let savedStrict = interpreter.strict
                interpreter.strict = true
                defer { interpreter.strict = savedStrict }
                return try operation()
            }
        }
    }

    /// Parse without instantiating declarations or executing any statements.
    package func checkSyntax(_ source: String, sourceName: String? = nil) throws {
        _ = try perform { try interpreter.parse(source, sourceName: sourceName) }
    }

    /// A nil result requests more source. A completed program can return JavaScript undefined.
    package func evaluateInput(_ source: String) throws -> JSValue? {
        try perform {
            let program: JSProgramNode
            do { program = try interpreter.parse(source) } catch let failure as JSSyntaxFailure
                where failure.atEndOfInput
            { return nil }
            return try interpreter.run(program)
        }
    }

    /// Creates a native Array, preserving the element values without interpolating source text.
    package func makeDate(milliseconds: Double) -> JSObject {
        interpreter.makeDate(time: milliseconds)
    }

    package func makeArray(_ elements: [JSValue]) throws -> JSValue {
        try requireLive()
        for value in elements {
            if case .object(let object) = value, let realm = object.realm, realm !== interpreter.realm {
                throw JSError.type("array element belongs to a different context")
            }
            interpreter.realm.adopt(value)
        }
        return .object(interpreter.makeArray(elements))
    }

    /// Installed by a host with an independent lifetime, such as a worker.
    /// The check runs on the executing thread and must never call into the realm.
    package func setInterruptionCheck(_ check: @escaping @Sendable () -> Bool) {
        interpreter.interruptionRequested = check
    }

    /// A nested host operation may shorten an outer budget, never extend it.
    package func withInterruptionCheck<T>(
        _ check: @escaping @Sendable () -> Bool,
        operation: () -> T
    ) -> T {
        let previous = interpreter.interruptionRequested
        interpreter.interruptionRequested = { check() || previous?() == true }
        defer { interpreter.interruptionRequested = previous }
        return operation()
    }

    package func serializeStructuredClone(
        _ value: JSValue,
        limits: JSStructuredCloneLimits = .default
    ) throws -> JSStructuredClone {
        try perform {
            try interpreter.withActivation {
                try JSStructuredCloneSerializer(interpreter: interpreter, limits: limits).serialize(value)
            }
        }
    }

    package func reconstructStructuredClone(_ clone: JSStructuredClone) throws -> JSValue {
        try reconstructStructuredClone(clone, transfers: [])
    }

    package func reconstructStructuredClone(_ clone: JSStructuredClone, transfers: [JSObject]) throws
        -> JSValue
    {
        try perform {
            try JSStructuredCloneReconstructor(context: self).reconstruct(
                clone,
                transfers: transfers
            )
        }
    }

    /// The host may perform a checkpoint after unwinding the outermost callback.
    package var isExecuting: Bool { interpreter.activations != 0 }

    /// Web IDL long conversion for host bindings running inside this realm.
    package func int32(_ value: JSValue) throws -> Int32 {
        try requireLive()
        return try interpreter.toInt32(value)
    }

    /// Use ordinary property access and conversion for host dictionaries,
    /// including inherited properties and JavaScript getters.
    package func property(_ key: String, of value: JSValue) throws -> JSValue {
        try requireLive()
        return try interpreter.getValue(value, key)
    }

    /// Ordinary assignment for hosts, including inherited setters and proxy traps.
    package func setProperty(_ key: String, of object: JSObject, to value: JSValue) throws -> Bool {
        try requireLive()
        return try interpreter.set(object, key, value, receiver: .object(object))
    }

    /// Checks an ordinary property, including inherited members, for Web IDL
    /// dictionaries whose distinction between omitted and false is observable.
    package func hasProperty(_ key: String, of value: JSValue) throws -> Bool {
        try requireLive()
        let object = try interpreter.toObject(value)
        return try interpreter.hasProperty(object, key)
    }

    package func string(_ value: JSValue) throws -> String {
        try javaScriptString(value).text
    }

    /// ToString for host operations that compare code units before converting to scalar text.
    package func javaScriptString(_ value: JSValue) throws -> JSString {
        try requireLive()
        return try interpreter.toJSString(value)
    }

    /// Converts a callable value from this realm into a stable host callback.
    public func callback(from value: JSValue) throws -> JSCallback {
        try requireLive()
        guard case .object(let function) = value, function.realm === interpreter.realm,
            function.isCallable
        else {
            throw JSError.type("value is not a callable from this context")
        }
        return JSCallback(function: function)
    }

    /// Invokes a callback with a supplied JavaScript receiver and arguments.
    /// Nested invocations share the surrounding execution budget.
    @discardableResult
    public func invoke(
        _ callback: JSCallback,
        this receiver: JSValue = .undefined,
        arguments: [JSValue] = []
    ) throws -> JSValue {
        try perform { try invokeCallback(callback, this: receiver, arguments: arguments) }
    }

    /// Property access can itself run script. Keep lookup and invocation in
    /// the same activation and report a thrown getter like a thrown method.
    package func invokeMethod(_ name: String, on receiver: JSValue, arguments: [JSValue]) throws -> JSValue {
        try perform {
            try interpreter.withActivation {
                let method = try property(name, of: receiver)
                return try invokeCallback(callback(from: method), this: receiver, arguments: arguments)
            }
        }
    }

    /// A host method returning to script must propagate the original thrown value.
    package func invokeCallback(
        _ callback: JSCallback,
        this receiver: JSValue,
        arguments: [JSValue]
    ) throws -> JSValue {
        try requireLive()
        guard callback.function.realm === interpreter.realm else {
            throw JSError.type("callback belongs to a different context")
        }
        interpreter.realm.adopt(receiver)
        for argument in arguments { interpreter.realm.adopt(argument) }
        return try interpreter.invoke(callback.function, this: receiver, arguments)
    }

    /// Appends a host callback to this realm's language-job FIFO.
    ///
    /// Its return value is intentionally discarded when the job runs. The
    /// embedding application calls `performMicrotaskCheckpoint()` at its
    /// chosen task boundary to deliver callbacks and Promise reactions.
    public func enqueueMicrotask(
        _ callback: JSCallback,
        this receiver: JSValue = .undefined,
        arguments: [JSValue] = []
    ) throws {
        try requireLive()
        guard callback.function.realm === interpreter.realm else {
            throw JSError.type("callback belongs to a different context")
        }
        interpreter.realm.adopt(receiver)
        for argument in arguments { interpreter.realm.adopt(argument) }
        try interpreter.enqueueCallbackJob(callback.function, this: receiver, arguments: arguments)
    }

    /// Appends embedding work to the same FIFO as JavaScript Promise reactions.
    /// This is package-only so a web embedding can preserve microtask ordering
    /// without exposing native closures to script.
    package func enqueueMicrotask(_ operation: @escaping () throws -> Void) throws {
        try requireLive()
        try interpreter.enqueueHostMicrotask(operation)
    }

    /// The handler should only update host bookkeeping. It runs during promise settlement.
    package var promiseRejectionTracker: ((JSPromiseRejectionEvent) -> Void)? {
        get { interpreter.promiseRejectionTracker }
        set { if !invalidated { interpreter.promiseRejectionTracker = newValue } }
    }

    /// Drains a bounded FIFO of Promise reactions and host microtasks.
    @discardableResult
    public func performMicrotaskCheckpoint() throws -> JSJobCheckpoint {
        try performMicrotaskCheckpoint { _ in }
    }

    /// Promise jobs wait for a checkpoint. Script of another realm can queue them here.
    package var hasQueuedJobs: Bool { interpreter.pendingJobCount > 0 }

    /// Consume the source details before another job can replace them.
    package func performMicrotaskCheckpoint(onUncaught: (JSError) -> Void) throws -> JSJobCheckpoint {
        try requireLive()
        defer { settle() }
        return interpreter.performMicrotaskCheckpoint(onUncaught: onUncaught)
    }

    /// Creates a native Promise that a host operation may settle later.
    package func makePromise(handled: Bool = false) throws -> JSHostPromise {
        try perform {
            let capability = interpreter.newPromiseCapability()
            capability.promise.promise?.isHandled = handled
            return JSHostPromise(capability: capability)
        }
    }

    /// Preserve an arbitrary script reason for later use with reject(_:because:).
    package func rejectionReason(_ value: JSValue) throws -> any Error {
        try requireLive()
        if case .object(let object) = value, object.realm !== interpreter.realm {
            throw JSError.type("rejection reason belongs to a different context")
        }
        return JSThrow(value: value)
    }

    /// Adopt a value or thenable using this realm's intrinsics. The reaction runs as a Promise job.
    /// Forward failures with `reject(_:because:)` to retain the original JavaScript rejection value.
    /// Errors thrown by the reaction itself are reported at the microtask checkpoint.
    /// Hold script state in `captures` and refer to it weakly from the closure so the cycle
    /// pass can see the full chain from either handler, including after it becomes a queued job.
    package func observePromise(
        _ value: JSValue,
        retaining captures: (any JSReferenceHolder)? = nil,
        _ reaction: @escaping (Result<JSValue, any Error>) throws -> Void
    ) throws {
        try installPromiseObserver(value, retaining: captures, reaction) {
            try interpreter.promiseResolve(interpreter.realm.adopt(value))
        }
    }

    /// Attach reactions to an existing promise without PromiseResolve, which
    /// would run a script-defined constructor getter on an internal promise.
    package func observeNativePromise(
        _ value: JSValue,
        retaining captures: (any JSReferenceHolder)? = nil,
        _ reaction: @escaping (Result<JSValue, any Error>) throws -> Void
    ) throws {
        try installPromiseObserver(value, retaining: captures, reaction) {
            try interpreter.requireObject(value, "Promise observer")
        }
    }

    private func installPromiseObserver(
        _ value: JSValue,
        retaining captures: (any JSReferenceHolder)?,
        _ reaction: @escaping (Result<JSValue, any Error>) throws -> Void,
        promise: () throws -> JSObject
    ) throws {
        try perform {
            if case .object(let object) = value, let realm = object.realm, realm !== interpreter.realm {
                throw JSError.type("promise input belongs to a different context")
            }
            if let owner = captures as? JSObject, owner.realm !== interpreter.realm {
                throw JSError.type("promise observer belongs to a different context")
            }
            try interpreter.withActivation {
                let promise = try promise()
                let fulfilled = interpreter.makeBuiltin("", 1, capturing: captures) { _, _, arguments, _ in
                    try reaction(.success(arguments.at(0)))
                    return .undefined
                }
                let rejected = interpreter.makeBuiltin("", 1, capturing: captures) { _, _, arguments, _ in
                    try reaction(.failure(JSThrow(value: arguments.at(0))))
                    return .undefined
                }
                try interpreter.performPromiseThen(
                    promise,
                    onFulfilled: .object(fulfilled),
                    onRejected: .object(rejected),
                    capability: nil
                )
            }
        }
    }

    /// Resolves a host Promise with a realm-owned JavaScript value.
    package func resolve(_ promise: JSHostPromise, with value: JSValue) throws {
        try perform {
            let capability = try requireHostPromise(promise)
            interpreter.realm.adopt(value)
            _ = try interpreter.invoke(capability.resolve, this: .undefined, [value])
        }
    }

    /// Rejects a host Promise with a JavaScript TypeError.
    package func reject(_ promise: JSHostPromise, typeError message: String) throws {
        try reject(promise, because: JSError.type(message))
    }

    /// Forward the original script reason to host callbacks in the same realm.
    package func rejectionValue(for error: any Error) throws -> JSValue {
        try requireLive()
        guard let reason = interpreter.catchValue(for: error) else { throw error }
        if case .object(let object) = reason, object.realm !== interpreter.realm {
            throw JSError.type("rejection reason belongs to a different context")
        }
        return reason
    }

    /// Preserve script exceptions raised by conversions or property access.
    package func reject(_ promise: JSHostPromise, because error: any Error) throws {
        try perform {
            let capability = try requireHostPromise(promise)
            let reason = try rejectionValue(for: error)
            _ = try interpreter.invoke(capability.reject, this: .undefined, [reason])
        }
    }

    /// Parses JSON into this realm and resolves the Promise, or rejects it with
    /// the JavaScript SyntaxError raised by the JSON intrinsic.
    package func resolve(_ promise: JSHostPromise, json text: String) throws {
        try perform {
            let capability = try requireHostPromise(promise)
            // The parser charges steps before invoking the resolver. The host
            // can enter here on a different thread from the previous script.
            try interpreter.withActivation {
                do {
                    let value = try interpreter.parseJSON(JSString(text))
                    _ = try interpreter.invoke(capability.resolve, this: .undefined, [value])
                } catch {
                    guard let reason = interpreter.catchValue(for: error) else { throw error }
                    _ = try interpreter.invoke(capability.reject, this: .undefined, [reason])
                }
            }
        }
    }

    /// Creates a realm-owned fixed-length buffer with a copy of host-provided bytes.
    package func makeArrayBuffer(copying bytes: [UInt8]) throws -> JSValue {
        try perform { .object(try interpreter.makeArrayBuffer(copying: bytes)) }
    }

    /// Copies the bytes from a realm-owned `ArrayBuffer` for a host boundary.
    package func copiedArrayBufferBytes(_ value: JSValue) throws -> [UInt8] {
        try perform { try interpreter.copiedArrayBufferBytes(value) }
    }

    /// Releases script references after the owning document has finished using its realm.
    public func invalidate() {
        guard !invalidated else { return }
        invalidated = true
        hostClonePrototypes.removeAll()
        interpreter.discardJobs()
        settle()
    }

    /// Frees script objects that only reference cycles keep alive. The context does this by itself
    /// as allocations accumulate, so a host calls it only to reclaim memory at a time it chooses.
    /// Explicit host requests require an idle context. During execution only
    /// the interpreter can initiate a pass, without evicting host cache entries.
    @discardableResult
    package func collectCycles() -> JSCycleCollection {
        guard canCollectCycles else { return JSCycleCollection(examined: 0, reclaimed: 0) }
        return interpreter.realm.collectCycles(in: interpreter, cache: hostObjectCache)
    }

    /// Whether no call into this context is running.
    var canCollectCycles: Bool {
        !invalidated && interpreter.activations == 0 && !interpreter.realm.collecting
    }

    /// Makes the next cycle pass due sooner, because scripts here now keep another realm alive.
    package func countAllocations(of other: JSContext) {
        interpreter.realm.countAllocations(of: other.interpreter.realm)
    }

    /// Installs an explicit bridge from JavaScript to the embedding application.
    /// The bridge is visible in the global object as a callable function.
    public func setHostFunction(_ name: String, body: @escaping ([JSValue]) throws -> JSValue) {
        guard !invalidated else { return }
        interpreter.hostFunctions[name] = body
        let function = interpreter.makeFunction(
            .host(name),
            prototype: interpreter.functionPrototype
        )
        function.defineOwn("name", .hidden(.string(name)))
        interpreter.globalObject.defineOwn(name, JSProperty(slot: .data(.object(function))))
    }

    /// HostGetCodeForEval and the compilation check for direct and indirect eval.
    /// Returning nil leaves the object untouched. The policy receives whether the
    /// source came from a host-recognized object instead of a primitive string.
    package func setEvalHooks(
        codeForObject: @escaping (JSObject) -> String?,
        allowsCompilation: @escaping (JSString, Bool) throws -> Bool
    ) {
        guard !invalidated else { return }
        interpreter.getCodeForEval = codeForObject
        interpreter.allowsEval = allowsCompilation
    }

    /// Installs the embedding operation used by `import()` expressions in this realm.
    /// The resolver's result becomes the fulfilled value of the returned Promise.
    package func setDynamicImportHandler(_ handler: @escaping JSDynamicImportHandler) {
        guard !invalidated else { return }
        interpreter.dynamicImportHandler = handler
    }

    package var globalObject: JSObject { interpreter.globalObject }
    package var globalPropertyNames: [String] { globalObject.ownKeys() }

    /// Publish a realm-local error type for native bindings. Treat the constructor
    /// as a public name only. Throwing must never execute script that replaced it.
    @discardableResult
    package func installHostException(
        _ name: String,
        length: Int = 0,
        inheriting parent: JSHostExceptionType? = nil,
        publish: Bool = true,
        constants: [(String, JSValue)] = [],
        attributes: [(String, (JSHostException) -> JSValue)],
        initialize:
            @escaping ([JSValue], (JSValue) throws -> String) throws -> (JSHostException, [String: JSValue])
    ) -> JSHostExceptionType? {
        guard !invalidated else { return nil }
        let prototype = interpreter.makeObject(prototype: parent?.prototype ?? interpreter.errorPrototype)
        interpreter.defineTag(prototype, name)
        let slots = attributes.map { (JSPrivateName($0.0), $0.1) }
        for (key, _) in slots {
            let get = interpreter.getter(prototype, key.name) { vm, receiver, _, _ in
                try vm.privateGet(receiver, key)
            }
            prototype.defineOwn(key.name, JSProperty(slot: .accessor(getter: get, setter: nil)))
        }

        func setDefaults(_ object: JSObject, _ exception: JSHostException) {
            parent?.initialize(object, exception)
            for (key, read) in slots {
                object.setHostSlot(key, read(exception))
            }
        }

        func make(_ vm: JSInterpreter, _ exception: JSHostException, _ prototype: JSObject) -> JSObject {
            let object = vm.makeObject(prototype: prototype, kind: .error)
            setDefaults(object, exception)
            return object
        }

        let constructor = interpreter.makeConstructor(name, length, prototype: prototype) {
            vm,
            _,
            arguments,
            target in
            guard let target else { throw JSError.type("\(name) requires 'new'") }
            let instancePrototype = try vm.prototype(forNew: target, default: prototype)
            let (exception, values) = try initialize(arguments.isEmpty ? [] : Array(arguments), vm.toString)
            let instance = make(vm, exception, instancePrototype)
            for (key, _) in slots {
                if let value = values[key.name] { instance.setHostSlot(key, value) }
            }
            return .object(instance)
        }
        if let parent { constructor.prototype = parent.constructor }
        for (key, value) in constants {
            let property = JSProperty(slot: .data(value), writable: false, configurable: false)
            prototype.defineOwn(key, property)
            constructor.defineOwn(key, property)
        }
        if publish {
            let fallback = parent == nil ? nil : interpreter.makeHostException
            interpreter.makeHostException = { vm, exception in
                if let fallback, exception.name != name { return fallback(vm, exception) }
                return make(vm, exception, prototype)
            }
            interpreter.globalObject.defineOwn(name, .hidden(.object(constructor)))
        }
        return JSHostExceptionType(constructor: constructor, prototype: prototype, initialize: setDefaults) {
            [weak interpreter] exception in
            guard let interpreter else { return exception }
            return JSThrow(value: .object(make(interpreter, exception, prototype)))
        }
    }

    /// Install a host's named properties on the prototype chain so ordinary global
    /// bindings can shadow them without deleting or mutating the host's values.
    /// Web IDL §3.7.4 puts them behind the global's interface prototype object.
    package func installGlobalNames(
        keys: @escaping () -> [String],
        value: @escaping (String) -> JSValue?
    ) {
        let interface = globalObject.prototype
        let hasHostInterface = interface != nil && interface !== interpreter.objectPrototype
        let names = JSObject(prototype: hasHostInterface ? interface?.prototype : interface)
        interpreter.realm.add(names)
        interpreter.defineTag(names, "WindowProperties")
        names.defineLiveProperties(writable: true, keys: keys, value: value)
        if hasHostInterface, let interface {
            interface.prototype = names
        } else {
            globalObject.prototype = names
        }
    }

    /// Gives a host array-like object the standard Array iterator. The iterator
    /// reads indexed properties and `length` lazily, so it also supports live
    /// DOM collections without coupling the interpreter to the DOM.
    package func installArrayLikeIterator(on object: JSObject) {
        guard !invalidated, let arrayValues = interpreter.arrayValues else { return }
        object.defineOwn(.symbol(interpreter.symbols.iterator), .hidden(.object(arrayValues)))
    }

    /// Publishes a value to the persistent global object. This is intended for
    /// explicit Web IDL bindings such as `document` and `window`.
    public func setGlobal(_ name: String, value: JSValue) {
        guard !invalidated else { return }
        interpreter.realm.adopt(value)
        interpreter.globalObject.defineOwn(name, JSProperty(slot: .data(value)))
    }

    func requireLive() throws {
        guard !invalidated else { throw JSError.host("context is invalidated") }
    }

    func requireHostPromise(_ promise: JSHostPromise) throws -> JSPromiseCapability {
        guard promise.capability.promise.realm === interpreter.realm else {
            throw JSError.type("host promise belongs to a different context")
        }
        return promise.capability
    }

    /// A synchronous operation initiated by another realm. A thrown value
    /// must cross the same boundary as a returned value before JS catches it.
    package func withRealmAccess<Result>(
        translatingErrors translate: (JSValue) throws -> JSValue,
        _ operation: () throws -> Result
    ) throws -> Result {
        try requireLive()
        defer { settle() }
        do {
            return try interpreter.withActivation(operation)
        } catch let error as JSThrow {
            throw JSThrow(value: try translate(error.value))
        }
    }

    func perform<Result>(_ operation: () throws -> Result) throws -> Result {
        try requireLive()
        defer { settle() }
        do { return try operation() } catch { throw interpreter.hostError(for: error) }
    }

    /// Runs once the outermost script activation has unwound, when no call frame holds a value.
    private func settle() {
        guard interpreter.activations == 0 else { return }
        if invalidated {
            interpreter.releaseObjectGraph()
        } else if interpreter.realm.isDueForCollection || interpreter.realm.needsIdleCollection {
            interpreter.realm.collectCycles(in: interpreter, cache: hostObjectCache)
        }
    }
}
