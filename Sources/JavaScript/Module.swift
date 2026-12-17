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
package final class JSModuleRecord {
    package var requestedModules: [JSModuleRequest] { program.moduleRequests }
    package var requestedSpecifiers: [String] { requestedModules.map(\.specifier) }
    fileprivate let program: JSProgramNode
    fileprivate let imports: [JSImportEntry]
    fileprivate let exports: [JSExportEntry]
    fileprivate let importMeta: JSObject
    fileprivate weak var context: JSContext?
    fileprivate var scope: JSScope?
    fileprivate var identity: String?
    fileprivate var namespace: JSObject?
    fileprivate var state = State.new

    fileprivate enum State { case new, linking, linked, evaluating, evaluated, failed }
    fileprivate var failure: Error?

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

    @discardableResult package func evaluate(_ entry: String) throws -> JSValue {
        try context.performModuleOperation { try run(entry, depth: 0) }
    }

    package func evaluate(_ entry: String, resolving promise: JSHostPromise) throws {
        try context.performModuleOperation {
            // Preserve the original thrown value before the host converts it to an error.
            do {
                _ = try run(entry, depth: 0)
                try context.resolve(promise, with: namespace(entry))
            } catch {
                try context.reject(promise, because: error)
            }
        }
    }

    private func namespace(_ entry: String) throws -> JSValue {
        let record = try link(entry, depth: 0)
        return .object(try namespace(for: record, depth: 0))
    }

    private struct ExportResolutionKey: Hashable {
        let record: ObjectIdentifier
        let name: String
    }

    func run(_ identity: String, depth: Int) throws -> JSValue {
        guard depth < 128 else { throw JSError.range("module graph is too deep") }
        let record = try link(identity, depth: depth)
        if record.state == .failed, let failure = record.failure { throw failure }
        if record.state == .evaluated || record.state == .evaluating { return .undefined }
        record.state = .evaluating
        do {
            for request in record.requestedSpecifiers {
                _ = try run(resolve(identity, request), depth: depth + 1)
            }
            guard let scope = record.scope else {
                throw JSError.reference("module environment is unavailable")
            }
            let completion = try context.interpreter.executeList(record.program.body, in: scope)
            record.state = .evaluated
            if case .normal(let value) = completion { return value ?? .undefined }
            return .undefined
        } catch {
            record.failure = error
            record.state = .failed
            throw error
        }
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
        if record.state == .linked || record.state == .evaluating || record.state == .evaluated
            || record.state == .failed
        {
            return record
        }
        if record.state == .linking { return record }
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
        guard seen.insert(ExportResolutionKey(record: ObjectIdentifier(record), name: name)).inserted else {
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
            if let candidate, candidate.scope !== found.scope || candidate.name != found.name {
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
    ) throws -> Set<String> {
        guard depth < 128 else { throw JSError.range("module graph is too deep") }
        guard let identity = record.identity else { return [] }
        guard visited.insert(ObjectIdentifier(record)).inserted else { return [] }
        var names: Set<String> = []
        for entry in record.exports {
            switch entry {
            case .local(let exportedName, _), .indirect(let exportedName, _, _): names.insert(exportedName)
            case .all(let request):
                let target = try link(request, from: identity, depth: depth + 1)
                var inherited = try exportedNames(from: target, depth: depth + 1, visited: &visited)
                inherited.remove("default")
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
        for name in names.sorted() {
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
