import Foundation
import JavaScript
import WebAssembly

/// The WebAssembly JS API for a single document or worker realm.
package final class WebAssemblyHost {
    let context: JSContext
    let namespace: JSObject
    let limits: WebAssemblyExecutionLimits

    private var prototypes: [String: JSObject] = [:]
    private struct WeakWrapper {
        weak var object: JSObject?
    }
    private var wrappers: [ExternalKey: WeakWrapper] = [:]
    private var nextSweep = 256

    private final class Compiled {
        let module: WebAssemblyValidatedModule
        init(_ module: WebAssemblyValidatedModule) { self.module = module }
    }

    private final class Instance {
        let exports: JSObject
        init(exports: JSObject) { self.exports = exports }
    }

    package init(context: JSContext) {
        self.context = context
        limits = MemoryBuffer.executionLimits(in: context)
        namespace = context.installHostNamespace("WebAssembly")
        for name in ["CompileError", "LinkError", "RuntimeError"] {
            context.installHostError(name, on: namespace)
        }
        installModule()
        installInstance()
        installMemory()
        installTable()
        installGlobal()
        installOperations()
    }

    /// The host owns the intrinsics even if a script overwrites the namespace.
    func interface(
        _ name: String,
        length: Int,
        initialize: @escaping (WebAssemblyHost, JSObject, [JSValue]) throws -> Void
    ) -> JSHostInterface {
        let type = context.installHostInterface(
            name,
            length: length,
            on: namespace,
            tag: "WebAssembly." + name
        ) { [weak self] object, args in
            guard let self else { throw JSError.host("Realm has been closed") }
            try initialize(self, object, args)
        }
        prototypes[name] = type.prototype
        return type
    }

    func method(
        _ name: String,
        on target: JSObject,
        length: Int,
        _ body: @escaping (WebAssemblyHost, [JSValue]) throws -> JSValue
    ) {
        target[name] = .object(
            context.makeHostFunction(name, length: length) { [weak self] args in
                guard let self else { throw JSError.host("Realm has been closed") }
                return try body(self, args)
            }
        )
    }

    func wrap(_ name: String, _ state: AnyObject) throws -> JSObject {
        guard let prototype = prototypes[name] else { throw JSError.host("Unknown host interface") }
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = state
        return object
    }

    func remember(_ object: JSObject, as key: ExternalKey) {
        if wrappers.count >= nextSweep {
            wrappers = wrappers.filter { $0.value.object != nil }
            nextSweep = max(256, wrappers.count * 2)
        }
        wrappers[key] = WeakWrapper(object: object)
    }

    func wrapper(for key: ExternalKey) -> JSObject? { wrappers[key]?.object }

    private func installModule() {
        let type = interface("Module", length: 1) { host, object, args in
            object.hostState = try host.compile(host.bytes(args.first ?? .undefined))
        }
        guard case .object(let constructor) = type.prototype["constructor"] else { return }
        method("exports", on: constructor, length: 1) { host, args in
            let module: Compiled = try state(args.first)
            return try host.context.makeArray(
                module.module.declarations.exports.map { item in
                    let result = try host.context.makeObject()
                    result["name"] = .string(item.name)
                    result["kind"] = .string(item.descriptor.name)
                    return .object(result)
                }
            )
        }
        method("imports", on: constructor, length: 1) { host, args in
            let module: Compiled = try state(args.first)
            return try host.context.makeArray(
                module.module.declarations.imports.map { item in
                    let result = try host.context.makeObject()
                    result["module"] = .string(item.module)
                    result["name"] = .string(item.name)
                    result["kind"] = .string(item.descriptor.name)
                    return .object(result)
                }
            )
        }
        method("customSections", on: constructor, length: 2) { host, args in
            let module: Compiled = try state(args.first)
            guard args.count >= 2 else { throw JSError.type("The custom section name is required") }
            let name = try host.context.string(args[1])
            let sections = module.module.module.customSections(named: name)
            return try host.context.makeArray(sections.map { try host.context.makeArrayBuffer(copying: $0) })
        }
    }

    private func installInstance() {
        let type = interface("Instance", length: 1) { host, object, args in
            let module: Compiled = try state(args.first)
            object.hostState = try host.instantiate(module, imports: args.imports)
        }
        type.getter("exports") { receiver in
            let instance: Instance = try state(receiver)
            return .object(instance.exports)
        }
    }

    private func installOperations() {
        method("validate", on: namespace, length: 1) { host, args in
            let bytes = try host.bytes(args.first ?? .undefined)
            return .boolean((try? host.compile(bytes)) != nil)
        }
        method("compile", on: namespace, length: 1) { host, args in
            try host.promise {
                let bytes = try host.bytes(args.first ?? .undefined)
                return { host in .object(try host.wrap("Module", host.compile(bytes))) }
            }
        }
        method("instantiate", on: namespace, length: 1) { host, args in
            try host.promise {
                let imports = try args.imports
                if case .object(let object) = args.first, let module = object.hostState as? Compiled {
                    return { host in
                        .object(try host.wrap("Instance", host.instantiate(module, imports: imports)))
                    }
                }
                let bytes = try host.bytes(args.first ?? .undefined)
                return { host in
                    let module = try host.compile(bytes)
                    let instance = try host.instantiate(module, imports: imports)
                    let result = try host.context.makeObject()
                    result["module"] = .object(try host.wrap("Module", module))
                    result["instance"] = .object(try host.wrap("Instance", instance))
                    return .object(result)
                }
            }
        }
    }

    /// Copy BufferSource input in the caller's turn. Link, run the start function and
    /// settle on a subsequent job, retaining the original script exception on rejection.
    private func promise(
        _ prepare: () throws -> (WebAssemblyHost) throws -> JSValue
    ) throws -> JSValue {
        let promise = try context.makePromise()
        do {
            let operation = try prepare()
            try context.enqueueMicrotask { [weak self] in
                guard let self else { return }
                do {
                    try context.resolve(promise, with: operation(self))
                } catch {
                    try context.reject(promise, because: error)
                }
            }
        } catch {
            try context.reject(promise, because: error)
        }
        return promise.value
    }

    private func bytes(_ source: JSValue) throws -> [UInt8] {
        try context.bufferSourceBytes(source, operation: "WebAssembly")
    }

    private func compile(_ bytes: [UInt8]) throws -> Compiled {
        do {
            return Compiled(try WebAssemblyModule(bytes: bytes).validate())
        } catch {
            throw context.hostError("CompileError", String(describing: error))
        }
    }

    private func instantiate(_ compiled: Compiled, imports: JSValue) throws -> Instance {
        let module = compiled.module
        do {
            let instance = try WebAssemblyInstance(
                module: module,
                limits: limits,
                isCancelled: { [weak context] in
                    Task.isCancelled || context?.interruptionRequested != false
                },
                imports: { item in
                    let source = try context.property(item.module, of: imports)
                    guard case .object = source else {
                        throw JSError.type("Import namespace must be an object")
                    }
                    let value = try context.property(item.name, of: source)
                    return try resolve(value, as: item.descriptor, in: module)
                }
            )
            let entries = try instance.mapExports { item, value in
                let functionName: String
                if case .function(let index) = item.descriptor {
                    functionName = String(index)
                } else {
                    functionName = item.name
                }
                return (item.name, try export(value, name: functionName))
            }
            return Instance(exports: context.frozenRecord(entries))
        } catch let failure as WebAssemblyLinkError {
            throw context.hostError("LinkError", String(describing: failure))
        } catch let trap as WebAssemblyTrap {
            throw runtimeError(trap)
        }
    }

    func runtimeError(_ trap: WebAssemblyTrap) -> any Error {
        switch trap {
        case .fuelExhausted, .cancelled: JSError.budgetExceeded("WebAssembly execution interrupted")
        default: context.hostError("RuntimeError", String(describing: trap))
        }
    }
}

func state<T: AnyObject>(_ value: JSValue?) throws -> T {
    guard case .object(let object) = value, let state = object.hostState as? T else {
        throw JSError.type("Invalid WebAssembly receiver or argument")
    }
    return state
}

extension Array where Element == JSValue {
    fileprivate var imports: JSValue {
        get throws {
            guard count > 1 else { return .undefined }
            switch self[1] {
            case .undefined, .object: return self[1]
            default: throw JSError.type("Imports must be an object")
            }
        }
    }
}

extension WebAssemblyImportDescriptor {
    fileprivate var name: String {
        switch self {
        case .function: "function"
        case .global: "global"
        case .memory: "memory"
        case .table: "table"
        case .tag: "tag"
        }
    }
}

extension WebAssemblyExportDescriptor {
    fileprivate var name: String {
        switch self {
        case .function: "function"
        case .global: "global"
        case .memory: "memory"
        case .table: "table"
        case .tag: "tag"
        }
    }
}
