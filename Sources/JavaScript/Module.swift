import Foundation

/// The active script or module supplied to the host for a dynamic import request.
package enum JSDynamicImportReferrer: Equatable {
    /// ECMA-262 §16.1.4. The host sets [[HostDefined]] to tell apart scripts with the same name.
    /// The name is nil for a script without one, and when no script is active.
    case script(String?, hostDefined: Int? = nil)
    case module(String?)
}

/// An engine-only request issued by an `import()` expression.
package struct JSDynamicImportRequest {
    package let request: JSModuleRequest
    package var specifier: String { request.specifier.text }
    package let referrer: JSDynamicImportReferrer
}

package typealias JSDynamicImportHandler = (JSDynamicImportRequest) throws -> JSValue

package enum JSModuleType: Hashable, Sendable {
    case javaScript, json
}

/// A resolved address may name distinct modules, even in the same realm.
package struct JSModuleKey: Hashable, Sendable {
    package let identity: String
    package let type: JSModuleType

    package init(_ identity: String, type: JSModuleType = .javaScript) {
        self.identity = identity
        self.type = type
    }
}

/// A module request includes its attributes even when the host only loads JavaScript.
package struct JSModuleRequest: Hashable {
    package struct Attribute: Hashable {
        package let key: JSString
        package let value: JSString
    }

    package let specifier: JSString
    /// WithClauseToAttributes sorts by key, independent of declaration order.
    package let attributes: [Attribute]

    /// InnerModuleLoading reports an unsupported key as SyntaxError, while
    /// EvaluateImportCall rejects it with TypeError before invoking the host.
    package func moduleType(dynamic: Bool = false) throws -> JSModuleType {
        if let attribute = attributes.first(where: { $0.key != "type" }) {
            let message = "unsupported import attribute '\(attribute.key)'"
            throw dynamic ? JSError.type(message) : JSError.syntax(message)
        }
        guard let attribute = attributes.first else { return .javaScript }
        guard attribute.value == "json" else { throw JSError.type("unsupported module type") }
        return .json
    }

    func javaScriptSpecifier() throws -> String {
        if let attribute = attributes.first {
            throw JSError.type("unsupported import attribute '\(attribute.key)'")
        }
        return specifier.text
    }
}

enum JSImportName: Equatable {
    case named(String)
    case namespace
}

struct JSImportEntry: Equatable {
    let request: JSModuleRequest
    let importedName: JSImportName
    let localName: String
}

enum JSExportEntry: Equatable {
    case local(exportedName: String, localName: String)
    case indirect(exportedName: String, request: JSModuleRequest, importedName: JSImportName)
    case all(request: JSModuleRequest)
}

/// A source text or synthetic module. The embedding host owns request resolution.
package final class JSModuleRecord: JSReferenceHolder {
    package var requestedModules: [JSModuleRequest] { program?.moduleRequests ?? [] }
    package var requestedSpecifiers: [String] { requestedModules.map(\.specifier.text) }
    fileprivate enum Body {
        case source(JSProgramNode)
        case syntheticDefault(JSValue)
    }

    fileprivate let body: Body
    var program: JSProgramNode? {
        if case .source(let program) = body { return program }
        return nil
    }
    fileprivate let imports: [JSImportEntry]
    let exports: [JSExportEntry]
    fileprivate let importMeta: JSObject?
    /// Stands for the names of the environment once it has all of them.
    fileprivate let layout = JSLayoutToken()
    fileprivate weak var context: JSContext?
    fileprivate var scope: JSScope?
    fileprivate var identity: String?
    fileprivate var namespace: JSObject?
    fileprivate var state = State.new

    fileprivate enum State { case new, linking, linked, evaluating, pending, evaluated, failed }
    fileprivate var failure: JSStoredError?

    // During the depth-first walk only ancestors already on the stack can form a cycle.
    fileprivate var ancestor = 0
    fileprivate var cycleRoot: JSModuleRecord?
    fileprivate var root: JSModuleRecord { cycleRoot ?? self }
    fileprivate var asyncOrder: Int?
    fileprivate var pendingDependencies = 0
    fileprivate var parents: [JSModuleRecord] = []
    fileprivate var promise: JSObject?
    var evaluationPromise: JSPromise? { root.promise?.promise }
    fileprivate var hasTopLevelAwait: Bool { program?.hasTopLevelAwait ?? false }

    package func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(scope)
        graph.visit(importMeta)
        if case .syntheticDefault(let value) = body { graph.visit(value) }
        graph.visit(namespace)
        graph.visit(promise)
        graph.visit(record: cycleRoot)
        parents.claimStorage()
        for parent in parents { graph.visit(record: parent) }
        failure?.visitReferences(&graph)
    }

    /// Returns the value of the last statement with one, if the caller wants it and nothing waits.
    fileprivate func execute(in interpreter: JSInterpreter, wantsValue: Bool = false) throws -> JSValue {
        guard let scope else { throw JSError.reference("module environment is unavailable") }
        let program: JSProgramNode
        switch body {
        case .syntheticDefault(let value):
            scope.bindings["default"] = JSScope.Binding(value: value, mutable: false)
            return .undefined
        case .source(let source):
            program = source
        }
        let code = program.function(
            JSProgramCode(
                keepsValue: wantsValue && !hasTopLevelAwait,
                lexicals: program.declarations.lexicals
            )
        )
        if let value = try interpreter.run(code, in: scope) {
            guard hasTopLevelAwait else { return value }
            guard case .object(let promise) = value else { return .undefined }
            try observe(promise, in: interpreter)
            return .undefined
        }
        let saved = interpreter.beginCode(strict: true, referrer: program.dynamicImportReferrer)
        defer { interpreter.endCode(saved) }
        if !hasTopLevelAwait {
            if case .normal(let value) = try interpreter.executeList(program.body, in: scope) {
                return value ?? .undefined
            }
            return .undefined
        }

        // Install internal reactions before running any code, including a synchronous throw.
        let capability = interpreter.newPromiseCapability()
        try observe(capability.promise, in: interpreter)
        try JSAsyncExecution(
            interpreter: interpreter,
            statements: program.body,
            scope: scope,
            capability: capability,
            strict: true
        ).start()
        return .undefined
    }

    /// Goes on with the modules that wait for this one when `promise` settles.
    private func observe(_ promise: JSObject, in interpreter: JSInterpreter) throws {
        let fulfilled = interpreter.makeBuiltin("", 0, capturing: self) { module, interpreter, _ in
            try module.fulfilled(in: interpreter)
            return .undefined
        }
        let rejected = interpreter.makeBuiltin("", 1, capturing: self) { module, interpreter, arguments in
            try module.reject(JSThrow(value: arguments.at(0)), in: interpreter)
            return .undefined
        }
        try interpreter.performPromiseThen(
            promise,
            onFulfilled: .object(fulfilled),
            onRejected: .object(rejected),
            capability: nil
        )
    }

    private func complete(in interpreter: JSInterpreter) throws {
        state = .evaluated
        parents.removeAll()
        if let promise { try interpreter.fulfillPromise(promise, value: .undefined) }
    }

    private func fulfilled(in interpreter: JSInterpreter) throws {
        guard state == .pending else { return }
        // Synchronous ancestors can run in this job. Gather them before executing so
        // a diamond resumes in original evaluation order, even across separate graphs.
        var work = [self]
        var ready: [JSModuleRecord] = []
        while let current = work.popLast() {
            for parent in current.parents where parent.state == .pending {
                parent.pendingDependencies -= 1
                guard parent.pendingDependencies == 0 else { continue }
                ready.append(parent)
                if !parent.hasTopLevelAwait { work.append(parent) }
            }
        }
        try complete(in: interpreter)
        ready.sort { ($0.asyncOrder ?? 0) < ($1.asyncOrder ?? 0) }
        for module in ready where module.state == .pending {
            do {
                _ = try module.execute(in: interpreter)
            } catch {
                try module.reject(error, in: interpreter)
                continue
            }
            if !module.hasTopLevelAwait { try module.complete(in: interpreter) }
        }
    }

    private func reject(_ error: Error, in interpreter: JSInterpreter) throws {
        guard let reason = interpreter.catchValue(for: error) else { throw error }
        var work = [self]
        while let module = work.popLast() {
            guard module.state == .pending else { continue }
            module.failure = .thrown(reason)
            module.state = .failed
            // A stack visits parents in registration order when pushed in reverse.
            work.append(contentsOf: module.parents.reversed())
            module.parents.removeAll()
            if let promise = module.promise { try interpreter.rejectPromise(promise, reason: reason) }
        }
    }

    init(
        program: JSProgramNode,
        imports: [JSImportEntry],
        exports: [JSExportEntry],
        importMeta: JSObject,
        context: JSContext
    ) {
        self.body = .source(program)
        self.imports = imports
        self.exports = exports
        self.importMeta = importMeta
        self.context = context
    }

    /// ECMA-262 CreateDefaultExportSyntheticModule. No source is evaluated.
    init(defaultExport: JSValue, context: JSContext) {
        body = .syntheticDefault(defaultExport)
        imports = []
        exports = [.local(exportedName: "default", localName: "default")]
        importMeta = nil
        self.context = context
    }
}

/// Links records supplied by an embedding host. Module identities and request resolution stay host-defined.
package final class JSModuleGraph {
    private let context: JSContext
    private let records: [JSModuleKey: JSModuleRecord]
    private let resolve: (String, JSModuleRequest) throws -> JSModuleKey

    init(
        context: JSContext,
        records: [JSModuleKey: JSModuleRecord],
        resolve: @escaping (String, JSModuleRequest) throws -> JSModuleKey
    ) {
        self.context = context
        self.records = records
        self.resolve = resolve
    }

    /// Resolve imports and initialize the module environments without executing the graph.
    package func link(_ entry: String) throws {
        try context.performModuleOperation { _ = try linkRecord(JSModuleKey(entry)) }
    }

    /// Synchronous callers retain the script completion. An asynchronous entry returns
    /// its evaluation Promise, which resolves to undefined when the whole cycle finishes.
    @discardableResult package func evaluate(_ entry: String) throws -> JSValue {
        try context.performModuleOperation {
            let (value, promise) = try start(JSModuleKey(entry), wantsValue: true)
            return promise.map(JSValue.object) ?? value
        }
    }

    /// Document and worker scripts report uncaught failures through the host checkpoint.
    package func evaluateScript(_ entry: String) throws {
        try context.performModuleOperation {
            let (_, promise) = try start(JSModuleKey(entry))
            if let promise {
                let interpreter = context.interpreter
                let rejected = interpreter.makeBuiltin("", 1) { _, _, arguments, _ in
                    throw JSThrow(value: arguments.at(0))
                }
                try interpreter.performPromiseThen(
                    promise,
                    onFulfilled: .undefined,
                    onRejected: .object(rejected),
                    capability: nil
                )
            }
        }
    }

    package func evaluate(_ entry: String, resolving promise: JSHostPromise) throws {
        try evaluate(JSModuleKey(entry), resolving: promise)
    }

    package func evaluate(_ entry: JSModuleKey, resolving promise: JSHostPromise) throws {
        try context.performModuleOperation {
            // Preserve the original thrown value before the host converts it to an error.
            do {
                let (_, pending) = try start(entry)
                let namespace = try namespace(for: linkRecord(entry))
                if let pending {
                    let interpreter = context.interpreter
                    let fulfilled = interpreter.makeBuiltin("", 0, capturing: namespace) { namespace, _, _ in
                        .object(namespace)
                    }
                    try interpreter.performPromiseThen(
                        pending,
                        onFulfilled: .object(fulfilled),
                        onRejected: .undefined,
                        capability: context.requireHostPromise(promise)
                    )
                } else {
                    try context.resolve(promise, with: .object(namespace))
                }
            } catch {
                try context.reject(promise, because: error)
            }
        }
    }

    private struct ExportResolutionKey: Hashable {
        let record: ObjectIdentifier
        let name: JSString
    }

    private func start(_ entry: JSModuleKey, wantsValue: Bool = false) throws -> (JSValue, JSObject?) {
        let record = try linkRecord(entry)
        var stack: [JSModuleRecord] = []
        let value: JSValue
        do {
            value = try run(record, wantsValue: wantsValue, stack: &stack)
        } catch {
            for module in stack {
                module.state = .failed
                module.failure = JSStoredError(error)
                module.parents.removeAll()
            }
            throw error
        }
        let root = record.root
        if let failure = root.failure { throw failure.error }
        if root.state == .pending, root.promise == nil { root.promise = context.interpreter.makePromise() }
        return (value, root.promise)
    }

    /// InnerModuleEvaluation. A back edge sees its ancestor before that ancestor
    /// has an async order, so no member waits for itself. Outside the component,
    /// all imports observe the evaluation of the cycle root.
    private func run(
        _ record: JSModuleRecord,
        wantsValue: Bool = false,
        stack: inout [JSModuleRecord]
    ) throws -> JSValue {
        try context.interpreter.checkStack()
        guard record.state == .linked else { return .undefined }
        guard let identity = record.identity else {
            throw JSError.reference("module identity is unavailable")
        }
        let index = stack.count
        record.state = .evaluating
        record.ancestor = index
        stack.append(record)
        for request in record.requestedModules {
            var dependency = try link(request, from: identity)
            _ = try run(dependency, stack: &stack)
            if dependency.state == .evaluating {
                record.ancestor = min(record.ancestor, dependency.ancestor)
            } else {
                dependency = dependency.root
                if let failure = dependency.failure { throw failure.error }
            }
            if dependency.asyncOrder != nil && dependency.state != .evaluated {
                record.pendingDependencies += 1
                dependency.parents.append(record)
            }
        }
        let interpreter = context.interpreter
        if record.pendingDependencies > 0 || record.hasTopLevelAwait {
            record.asyncOrder = interpreter.nextAsyncModuleOrder
            interpreter.nextAsyncModuleOrder += 1
        }
        let value =
            record.pendingDependencies == 0
            ? try record.execute(in: interpreter, wantsValue: wantsValue) : .undefined
        if record.ancestor == index {
            while let member = stack.popLast() {
                member.state = member.asyncOrder == nil ? .evaluated : .pending
                if member === record { break }
                member.cycleRoot = record
            }
        }
        return value
    }

    private func link(_ request: JSModuleRequest, from identity: String) throws -> JSModuleRecord {
        try linkRecord(resolve(identity, request))
    }

    private func linkRecord(_ key: JSModuleKey) throws -> JSModuleRecord {
        let identity = key.identity
        try context.interpreter.checkStack()
        guard let record = records[key], record.context === context else {
            throw JSError.reference("module record is unavailable")
        }
        if record.state != .new { return record }
        record.state = .linking
        record.identity = identity
        var linked = false
        defer {
            if !linked {
                record.scope = nil
                record.identity = nil
                record.namespace = nil
                record.state = .new
            }
        }
        let scope = context.interpreter.makeScope(parent: context.interpreter.globalScope)
        context.interpreter.registerScope(scope)
        scope.isVarScope = true
        scope.thisValue = .undefined
        scope.importMeta = record.importMeta
        switch record.body {
        case .source(let program):
            context.interpreter.instantiateModuleDeclarations(of: program, in: scope)
        case .syntheticDefault:
            scope.bindings["default"] = JSScope.Binding(value: .undefined, mutable: false)
        }
        record.scope = scope
        for request in record.requestedModules {
            _ = try link(request, from: identity)
        }
        for entry in record.exports {
            guard case .indirect(let exportedName, let request, let importedName) = entry else { continue }
            let target = try link(request, from: identity)
            switch importedName {
            case .named(let importedName):
                guard try resolved(importedName, from: target) != nil else {
                    throw JSError.syntax("module does not export '\(importedName)'")
                }
            case .namespace:
                scope.bindings[namespaceBindingName(exportedName)] = JSScope.Binding(
                    value: .object(try namespace(for: target)),
                    mutable: false
                )
            }
        }
        for entry in record.imports {
            let target = try link(entry.request, from: identity)
            switch entry.importedName {
            case .named(let importedName):
                guard let target = try resolved(importedName, from: target) else {
                    throw JSError.syntax("module does not export '\(importedName)'")
                }
                scope.declareImport(entry.localName, of: target)
            case .namespace:
                scope.bindings[entry.localName] = JSScope.Binding(
                    value: .object(try namespace(for: target)),
                    mutable: false
                )
            }
        }
        context.interpreter.setStaticLayout(scope, record.layout)
        scope.fixLayout()
        record.state = .linked
        linked = true
        return record
    }

    private func resolved(_ name: String, from record: JSModuleRecord) throws -> JSScope.ImportTarget? {
        var seen: Set<ExportResolutionKey> = []
        return try resolved(name, from: record, seen: &seen)
    }

    private func resolved(
        _ name: String,
        from record: JSModuleRecord,
        seen: inout Set<ExportResolutionKey>
    ) throws -> JSScope.ImportTarget? {
        try context.interpreter.checkStack()
        guard let identity = record.identity, let scope = record.scope else { return nil }
        guard
            seen.insert(ExportResolutionKey(record: ObjectIdentifier(record), name: JSString(name))).inserted
        else {
            return nil
        }
        for entry in record.exports {
            if case .local(let exportedName, let localName) = entry,
                exportedName.utf16.elementsEqual(name.utf16)
            {
                return JSScope.ImportTarget(scope: scope, name: localName)
            }
            if case .indirect(let exportedName, let request, let importedName) = entry,
                exportedName.utf16.elementsEqual(name.utf16),
                case .named(let name) = importedName
            {
                let target = try link(request, from: identity)
                return try resolved(name, from: target, seen: &seen)
            }
            if case .indirect(let exportedName, let request, .namespace) = entry,
                exportedName.utf16.elementsEqual(name.utf16)
            {
                let target = try link(request, from: identity)
                let binding = namespaceBindingName(exportedName)
                if scope.bindings[binding] == nil {
                    scope.bindings[binding] = JSScope.Binding(
                        value: .object(try namespace(for: target)),
                        mutable: false
                    )
                }
                return JSScope.ImportTarget(scope: scope, name: binding)
            }
        }
        guard name != "default", record.state != .linking else { return nil }
        var candidate: JSScope.ImportTarget?
        for case .all(let request) in record.exports {
            let target = try link(request, from: identity)
            guard let found = try resolved(name, from: target, seen: &seen) else {
                continue
            }
            if let candidate,
                candidate.scope !== found.scope || JSString(candidate.name) != JSString(found.name)
            {
                throw JSError.syntax("ambiguous module export '\(name)'")
            }
            candidate = found
        }
        return candidate
    }

    private func namespaceBindingName(_ exportedName: String) -> String {
        "\u{0}module namespace \(exportedName)"
    }

    private func exportedNames(
        from record: JSModuleRecord,
        visited: inout Set<ObjectIdentifier>
    ) throws -> Set<JSString> {
        try context.interpreter.checkStack()
        guard let identity = record.identity else { return [] }
        guard visited.insert(ObjectIdentifier(record)).inserted else { return [] }
        var names: Set<JSString> = []
        for entry in record.exports {
            switch entry {
            case .local(let exportedName, _), .indirect(let exportedName, _, _):
                names.insert(JSString(exportedName))
            case .all(let request):
                let target = try link(request, from: identity)
                var inherited = try exportedNames(from: target, visited: &visited)
                inherited.remove(JSString("default"))
                names.formUnion(inherited)
            }
        }
        return names
    }

    private func namespace(for record: JSModuleRecord) throws -> JSObject {
        if let namespace = record.namespace { return namespace }
        guard record.scope != nil else { throw JSError.reference("module environment is unavailable") }
        let interpreter = context.interpreter
        let namespace = interpreter.makeObject(prototype: nil)
        interpreter.defineTag(namespace, "Module")
        record.namespace = namespace
        var completed = false
        defer {
            if !completed { record.namespace = nil }
        }
        var visited: Set<ObjectIdentifier> = []
        let names = try exportedNames(from: record, visited: &visited)
        for name in names.map(\.text).sorted(by: { $0.utf16.lexicographicallyPrecedes($1.utf16) }) {
            guard var target = try resolved(name, from: record) else { continue }
            while let next = target.scope.importedBinding(named: target.name) { target = next }
            let binding = JSModuleNamespaceBinding(scope: target.scope, name: target.name)
            let getter = interpreter.makeBuiltin("get \(name)", 0, capturing: binding) {
                binding,
                interpreter,
                _ in
                if let storage = binding.readableStorage() { return storage.pointee }
                return try interpreter.readBinding(binding.name, in: binding.scope)
            }
            getter.native?.direct = JSModuleNamespaceBinding.readDirect
            namespace.defineOwn(
                name,
                JSProperty(slot: .accessor(getter: getter, setter: nil), configurable: false)
            )
        }
        namespace.restrictStored(.preventExtensions)
        completed = true
        return namespace
    }
}

/// Keeps a module namespace getter's target scope visible to cycle collection and caches its fixed slot.
private final class JSModuleNamespaceBinding: JSReferenceHolder {
    private(set) var scope: JSScope
    private(set) var name: String
    private var slot: Int32 = -1

    init(scope: JSScope, name: String) {
        self.scope = scope
        self.name = name
        resolveSlot()
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(scope)
    }

    @inline(__always)
    func readableStorage() -> UnsafePointer<JSValue>? {
        if slot < 0 { resolveSlot() }
        guard slot >= 0, scope.hasFixedLayout else { return nil }
        let binding = scope.bindings.fixedBinding(at: Int(slot))
        return binding.pointee.isReadable ? UnsafePointer(binding.valueStorage) : nil
    }

    private func resolveSlot() {
        while let next = scope.importedBinding(named: name) {
            scope = next.scope
            name = next.name
        }
        guard scope.hasFixedLayout,
            let index = scope.bindings.slotIndex(for: JSString(name), packed: name.packedASCII),
            let known = Int32(exactly: index)
        else { return }
        slot = known
    }

    static let readDirect: JSDirectBody = { arguments, _, result, _ in
        let callee = arguments.assumingMemoryBound(to: JSValue.self) - 2
        guard callee.isObject else { return false }
        return callee.knownObject._withUnsafeGuaranteedRef { object in
            guard let captures = unsafeDowncast(object, to: JSNativeFunction.self).captures,
                let binding = captures as? JSModuleNamespaceBinding,
                let storage = binding.readableStorage()
            else { return false }
            result.assumingMemoryBound(to: JSValue.self).initializeCopy(of: storage)
            return true
        }
    }
}
