import Foundation

enum JSImportName: Equatable {
    case named(String)
    case namespace
}

struct JSImportEntry: Equatable {
    let specifier: String
    let importedName: JSImportName
    let localName: String
}

enum JSExportEntry: Equatable {
    case local(exportedName: String, localName: String)
    case indirect(exportedName: String, specifier: String, importedName: JSImportName)
    case all(specifier: String)
}

/// Parsed ECMAScript module source. The embedding host owns the identity and resolves its requests.
package final class JSModuleRecord {
    package let requestedSpecifiers: [String]
    fileprivate let program: JSProgramNode
    fileprivate let imports: [JSImportEntry]
    fileprivate let exports: [JSExportEntry]
    fileprivate let importMeta: JSObject
    fileprivate weak var context: JSContext?
    fileprivate var scope: JSScope?
    fileprivate var identity: String?
    fileprivate var state = State.new

    fileprivate enum State { case new, linking, linked, evaluating, evaluated, failed }
    fileprivate var failure: Error?

    init(
        program: JSProgramNode,
        requestedSpecifiers: [String],
        imports: [JSImportEntry],
        exports: [JSExportEntry],
        importMeta: JSObject,
        context: JSContext
    ) {
        self.program = program
        self.requestedSpecifiers = requestedSpecifiers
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

    @discardableResult package func evaluate(_ entry: String) throws -> JSValue {
        try context.performModuleGraph(self, entry: entry)
    }

    func run(_ identity: String, depth: Int) throws -> JSValue {
        guard depth < 128 else { throw JSError.range("module graph is too deep") }
        let record = try link(identity, depth: depth)
        if record.state == .failed, let failure = record.failure { throw failure }
        if record.state == .evaluated || record.state == .evaluating { return .undefined }
        record.state = .evaluating
        for request in record.program.moduleRequests {
            _ = try run(resolve(identity, request), depth: depth + 1)
        }
        guard let scope = record.scope else { throw JSError.reference("module environment is unavailable") }
        let completion: JSCompletion
        do { completion = try context.interpreter.executeList(record.program.body, in: scope) } catch {
            record.failure = error
            record.state = .failed
            throw error
        }
        record.state = .evaluated
        if case .normal(let value) = completion { return value ?? .undefined }
        return .undefined
    }

    private func link(_ identity: String, depth: Int) throws -> JSModuleRecord {
        guard depth < 128 else { throw JSError.range("module graph is too deep") }
        guard let record = records[identity], record.context === context else {
            throw JSError.reference("module record is unavailable")
        }
        if record.state == .linked || record.state == .evaluating || record.state == .evaluated {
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
                record.state = .new
            }
        }
        let scope = context.interpreter.makeScope(parent: context.interpreter.globalScope)
        scope.isVarScope = true
        scope.thisValue = .undefined
        scope.importMeta = record.importMeta
        context.interpreter.instantiateModuleDeclarations(of: record.program, in: scope)
        scope.bindings["*default*"] = JSScope.Binding(value: .undefined, initialized: false)
        record.scope = scope
        for request in record.program.moduleRequests {
            _ = try link(resolve(identity, request), depth: depth + 1)
        }
        for entry in record.imports {
            let target = try link(resolve(identity, entry.specifier), depth: depth + 1)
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
                scope.bindings[entry.localName] = JSScope.Binding(value: .object(try namespace(for: target)))
            }
        }
        record.state = .linked
        linked = true
        return record
    }

    private func resolved(_ name: String, from record: JSModuleRecord, depth: Int) throws -> (
        scope: JSScope, name: String
    )? {
        guard depth < 128 else { throw JSError.range("module graph is too deep") }
        guard let identity = record.identity, let scope = record.scope else { return nil }
        for entry in record.exports {
            if case .local(let exportedName, let localName) = entry, exportedName == name {
                return (scope, localName)
            }
            if case .indirect(let exportedName, let request, let importedName) = entry, exportedName == name,
                case .named(let name) = importedName
            {
                let target = try link(resolve(identity, request), depth: depth + 1)
                return try resolved(name, from: target, depth: depth + 1)
            }
        }
        guard name != "default", record.state != .linking else { return nil }
        var candidate: (scope: JSScope, name: String)?
        for case .all(let request) in record.exports {
            let target = try link(resolve(identity, request), depth: depth + 1)
            guard let found = try resolved(name, from: target, depth: depth + 1) else { continue }
            if let candidate, candidate.scope !== found.scope || candidate.name != found.name {
                throw JSError.syntax("ambiguous module export '\(name)'")
            }
            candidate = found
        }
        return candidate
    }

    private func namespace(for record: JSModuleRecord) throws -> JSObject {
        guard let scope = record.scope else { throw JSError.reference("module environment is unavailable") }
        let namespace = JSObject()
        context.interpreter.realm.adopt(.object(namespace))
        for case .local(let exportedName, let localName) in record.exports {
            namespace.defineAccessor(
                exportedName,
                getter: { (try? self.context.interpreter.readBinding(localName, in: scope)) ?? .undefined }
            )
        }
        return namespace
    }
}
