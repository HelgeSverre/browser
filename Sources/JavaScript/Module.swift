import Foundation

/// The active script or module supplied to the host for a dynamic import request.
package enum JSDynamicImportReferrer: Equatable {
    case script(String?)
    case module(String?)
}

/// An engine-only request issued by an `import()` expression.
package struct JSDynamicImportRequest {
    package let specifier: String
    package let referrer: JSDynamicImportReferrer
}

package typealias JSDynamicImportHandler = (JSDynamicImportRequest) throws -> JSValue

/// A module request includes its attributes even when the host only loads JavaScript.
package struct JSModuleRequest: Hashable {
    package struct Attribute: Hashable {
        package let key: String
        package let value: String

        package static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.key.utf16.elementsEqual(rhs.key.utf16) && lhs.value.utf16.elementsEqual(rhs.value.utf16)
        }
    }

    package let specifier: String
    /// WithClauseToAttributes sorts by key, independent of declaration order.
    package let attributes: [Attribute]

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.specifier.utf16.elementsEqual(rhs.specifier.utf16) && lhs.attributes == rhs.attributes
    }

    package func javaScriptSpecifier() throws -> String {
        if let attribute = attributes.first {
            throw JSError.type("unsupported import attribute '\(attribute.key)'")
        }
        return specifier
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

/// Parsed ECMAScript module source. The embedding host owns the identity and resolves its requests.
package final class JSModuleRecord: JSReferenceHolder {
    package var requestedModules: [JSModuleRequest] { program.moduleRequests }
    package var requestedSpecifiers: [String] { requestedModules.map(\.specifier) }
    fileprivate let program: JSProgramNode
    fileprivate let imports: [JSImportEntry]
    let exports: [JSExportEntry]
    fileprivate let importMeta: JSObject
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
    fileprivate var hasTopLevelAwait: Bool { program.hasTopLevelAwait }

    package func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(scope)
        graph.visit(importMeta)
        graph.visit(namespace)
        graph.visit(promise)
        graph.visit(record: cycleRoot)
        parents.claimStorage()
        for parent in parents { graph.visit(record: parent) }
        failure?.visitReferences(&graph)
    }

    fileprivate func execute(in interpreter: JSInterpreter) throws -> JSValue {
        guard let scope else { throw JSError.reference("module environment is unavailable") }
        let savedStrict = interpreter.strict
        interpreter.strict = true
        defer { interpreter.strict = savedStrict }
        if !hasTopLevelAwait {
            if case .normal(let value) = try interpreter.executeList(program.body, in: scope) {
                return value ?? .undefined
            }
            return .undefined
        }

        // Install internal reactions before running any code, including a synchronous throw.
        let capability = interpreter.newPromiseCapability()
        let fulfilled = interpreter.makeBuiltin("", 0, capturing: self) { module, interpreter, _ in
            try module.fulfilled(in: interpreter)
            return .undefined
        }
        let rejected = interpreter.makeBuiltin("", 1, capturing: self) { module, interpreter, arguments in
            try module.reject(JSThrow(value: arguments.at(0)), in: interpreter)
            return .undefined
        }
        try interpreter.performPromiseThen(
            capability.promise,
            onFulfilled: .object(fulfilled),
            onRejected: .object(rejected),
            capability: nil
        )
        try JSAsyncExecution(
            interpreter: interpreter,
            statements: program.body,
            scope: scope,
            capability: capability,
            strict: true
        ).start()
        return .undefined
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
        self.program = program
        self.imports = imports
        self.exports = exports
        self.importMeta = importMeta
        self.context = context
    }
}

/// Links records supplied by an embedding host. Module identities and request resolution stay host-defined.
package final class JSModuleGraph {
    private let context: JSContext
    private let records: [String: JSModuleRecord]
    private let resolve: (String, String) throws -> String

    init(
        context: JSContext,
        records: [String: JSModuleRecord],
        resolve: @escaping (String, String) throws -> String
    ) {
        self.context = context
        self.records = records
        self.resolve = resolve
    }

    /// Resolve imports and initialize the module environments without executing the graph.
    package func link(_ entry: String) throws {
        try context.performModuleOperation { _ = try link(entry, depth: 0) }
    }

    /// Synchronous callers retain the script completion. An asynchronous entry returns
    /// its evaluation Promise, which resolves to undefined when the whole cycle finishes.
    @discardableResult package func evaluate(_ entry: String) throws -> JSValue {
        try context.performModuleOperation {
            let (value, promise) = try start(entry)
            return promise.map(JSValue.object) ?? value
        }
    }

    /// Document and worker scripts report uncaught failures through the host checkpoint.
    @discardableResult package func evaluateScript(_ entry: String) throws -> JSValue {
        try context.performModuleOperation {
            let (value, promise) = try start(entry)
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
            return value
        }
    }

    package func evaluate(_ entry: String, resolving promise: JSHostPromise) throws {
        try context.performModuleOperation {
            // Preserve the original thrown value before the host converts it to an error.
            do {
                let (_, pending) = try start(entry)
                let namespace = try namespace(for: link(entry, depth: 0), depth: 0)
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
        let name: JSName
    }

    private func start(_ entry: String) throws -> (JSValue, JSObject?) {
        let record = try link(entry, depth: 0)
        var stack: [JSModuleRecord] = []
        let value: JSValue
        do {
            value = try run(record, stack: &stack, depth: 0)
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
    private func run(_ record: JSModuleRecord, stack: inout [JSModuleRecord], depth: Int) throws -> JSValue {
        guard depth < 128 else { throw JSError.range("module graph is too deep") }
        guard record.state == .linked else { return .undefined }
        guard let identity = record.identity else {
            throw JSError.reference("module identity is unavailable")
        }
        let index = stack.count
        record.state = .evaluating
        record.ancestor = index
        stack.append(record)
        for request in record.requestedSpecifiers {
            var dependency = try link(resolve(identity, request), depth: depth + 1)
            _ = try run(dependency, stack: &stack, depth: depth + 1)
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
        let value = record.pendingDependencies == 0 ? try record.execute(in: interpreter) : .undefined
        if record.ancestor == index {
            while let member = stack.popLast() {
                member.state = member.asyncOrder == nil ? .evaluated : .pending
                if member === record { break }
                member.cycleRoot = record
            }
        }
        return value
    }

    private func link(_ request: JSModuleRequest, from identity: String, depth: Int) throws -> JSModuleRecord
    {
        try link(resolve(identity, request.javaScriptSpecifier()), depth: depth)
    }

    private func link(_ identity: String, depth: Int) throws -> JSModuleRecord {
        guard depth < 128 else { throw JSError.range("module graph is too deep") }
        guard let record = records[identity], record.context === context else {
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
        scope.isVarScope = true
        scope.thisValue = .undefined
        scope.importMeta = record.importMeta
        scope.dynamicImportReferrer = .module(record.program.sourceName)
        context.interpreter.instantiateModuleDeclarations(of: record.program, in: scope)
        record.scope = scope
        for request in record.requestedModules {
            _ = try link(request, from: identity, depth: depth + 1)
        }
        for entry in record.exports {
            guard case .indirect(let exportedName, let request, let importedName) = entry else { continue }
            let target = try link(request, from: identity, depth: depth + 1)
            switch importedName {
            case .named(let importedName):
                guard try resolved(importedName, from: target, depth: depth + 1) != nil else {
                    throw JSError.syntax("module does not export '\(importedName)'")
                }
            case .namespace:
                scope.bindings[namespaceBindingName(exportedName)] = JSScope.Binding(
                    value: .object(try namespace(for: target, depth: depth + 1)),
                    mutable: false
                )
            }
        }
        for entry in record.imports {
            let target = try link(entry.request, from: identity, depth: depth + 1)
            switch entry.importedName {
            case .named(let importedName):
                guard let target = try resolved(importedName, from: target, depth: depth + 1) else {
                    throw JSError.syntax("module does not export '\(importedName)'")
                }
                scope.bindings[entry.localName] = JSScope.Binding(
                    value: .undefined,
                    mutable: false,
                    imported: target
                )
            case .namespace:
                scope.bindings[entry.localName] = JSScope.Binding(
                    value: .object(try namespace(for: target, depth: depth + 1)),
                    mutable: false
                )
            }
        }
        record.state = .linked
        linked = true
        return record
    }

    private func resolved(_ name: String, from record: JSModuleRecord, depth: Int) throws -> (
        scope: JSScope, name: String
    )? {
        var seen: Set<ExportResolutionKey> = []
        return try resolved(name, from: record, depth: depth, seen: &seen)
    }

    private func resolved(
        _ name: String,
        from record: JSModuleRecord,
        depth: Int,
        seen: inout Set<ExportResolutionKey>
    ) throws -> (scope: JSScope, name: String)? {
        guard depth < 128 else { throw JSError.range("module graph is too deep") }
        guard let identity = record.identity, let scope = record.scope else { return nil }
        guard seen.insert(ExportResolutionKey(record: ObjectIdentifier(record), name: JSName(name))).inserted
        else {
            return nil
        }
        for entry in record.exports {
            if case .local(let exportedName, let localName) = entry,
                exportedName.utf16.elementsEqual(name.utf16)
            {
                return (scope, localName)
            }
            if case .indirect(let exportedName, let request, let importedName) = entry,
                exportedName.utf16.elementsEqual(name.utf16),
                case .named(let name) = importedName
            {
                let target = try link(request, from: identity, depth: depth + 1)
                return try resolved(name, from: target, depth: depth + 1, seen: &seen)
            }
            if case .indirect(let exportedName, let request, .namespace) = entry,
                exportedName.utf16.elementsEqual(name.utf16)
            {
                let target = try link(request, from: identity, depth: depth + 1)
                let binding = namespaceBindingName(exportedName)
                if scope.bindings[binding] == nil {
                    scope.bindings[binding] = JSScope.Binding(
                        value: .object(try namespace(for: target, depth: depth + 1)),
                        mutable: false
                    )
                }
                return (scope, binding)
            }
        }
        guard name != "default", record.state != .linking else { return nil }
        var candidate: (scope: JSScope, name: String)?
        for case .all(let request) in record.exports {
            let target = try link(request, from: identity, depth: depth + 1)
            guard let found = try resolved(name, from: target, depth: depth + 1, seen: &seen) else {
                continue
            }
            if let candidate, candidate.scope !== found.scope || JSName(candidate.name) != JSName(found.name)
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
        depth: Int,
        visited: inout Set<ObjectIdentifier>
    ) throws -> Set<JSName> {
        guard depth < 128 else { throw JSError.range("module graph is too deep") }
        guard let identity = record.identity else { return [] }
        guard visited.insert(ObjectIdentifier(record)).inserted else { return [] }
        var names: Set<JSName> = []
        for entry in record.exports {
            switch entry {
            case .local(let exportedName, _), .indirect(let exportedName, _, _):
                names.insert(JSName(exportedName))
            case .all(let request):
                let target = try link(request, from: identity, depth: depth + 1)
                var inherited = try exportedNames(from: target, depth: depth + 1, visited: &visited)
                inherited.remove(JSName("default"))
                names.formUnion(inherited)
            }
        }
        return names
    }

    private func namespace(for record: JSModuleRecord, depth: Int) throws -> JSObject {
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
        let names = try exportedNames(from: record, depth: depth, visited: &visited)
        for name in names.map(\.text).sorted(by: { $0.utf16.lexicographicallyPrecedes($1.utf16) }) {
            guard let target = try resolved(name, from: record, depth: depth) else { continue }
            let getter = interpreter.getter(namespace, name) { interpreter, _, _, _ in
                try interpreter.readBinding(target.name, in: target.scope)
            }
            namespace.defineOwn(
                name,
                JSProperty(slot: .accessor(getter: getter, setter: nil), configurable: false)
            )
        }
        namespace.extensible = false
        completed = true
        return namespace
    }
}
