import Foundation
import JavaScript
import Synchronization
import WebAssembly

/// The WebAssembly JS API for a single document or worker realm.
package final class WebAssemblyHost {
    let context: JSContext
    let namespace: JSObject
    let limits: WebAssemblyExecutionLimits
    private let allowsCompilation: Bool
    let jsTag = WebAssemblyTag(parameters: [.nullable(.external)])
    private let execution: WebAssemblyExecutionContext

    private var prototypes: [String: JSObject] = [:]
    private struct WeakWrapper {
        weak var object: JSObject?
    }
    private var wrappers: [ExternalKey: WeakWrapper] = [:]
    private var nextSweep = 256

    private final class Compiled {
        let module: WebAssemblyValidatedModule
        let options: CompileOptions
        init(_ module: WebAssemblyValidatedModule, options: CompileOptions) {
            self.module = module
            self.options = options
        }

        // Compiled code and options contain no objects from the source realm.
        // Keep instance state and other live wrappers in their owning realm.
        static func from(_ value: JSValue?) throws -> Compiled? {
            guard case .object(let object) = value else { return nil }
            return try object.checkedViewTarget().hostState as? Compiled
        }

        static func require(_ value: JSValue?) throws -> Compiled {
            guard let module = try from(value) else { throw JSError.type("Expected a WebAssembly.Module") }
            return module
        }
    }

    private final class Instance {
        let exports: JSObject
        init(exports: JSObject) { self.exports = exports }
    }

    /// Validation runs on the body reader. Its first validation failure is
    /// retained by the decoder until EOF, so a failed transfer takes precedence.
    package final class Compilation: Sendable {
        private let decoder = Mutex(WebAssemblyStreamingDecoder())

        package var validatedFunctionCount: Int { decoder.withLock { $0.validatedFunctionCount } }

        package func append(_ chunk: Data) {
            decoder.withLock { decoder in
                _ = try? decoder.append(chunk)
            }
        }

        fileprivate func finish() throws -> WebAssemblyValidatedModule {
            try decoder.withLock { try $0.finish() }
        }
    }

    package typealias ConsumeResponse =
        (JSValue, Compilation, @escaping (Result<Data, any Error>) throws -> Void) throws -> Void

    package init(
        context: JSContext,
        fuel: Int? = nil,
        allowsCompilation: Bool = true,
        interruptionCheck: (() -> Bool)? = nil,
        consumeResponse: @escaping ConsumeResponse
    ) {
        self.context = context
        self.allowsCompilation = allowsCompilation
        var bounds = MemoryBuffer.executionLimits(in: context)
        bounds.fuel = fuel
        limits = bounds
        let interrupted: () -> Bool =
            interruptionCheck ?? { [weak context] in
                context?.interruptionRequested != false
            }
        execution = WebAssemblyExecutionContext(
            limits: bounds,
            propagatesExceptions: true,
            makeCodeAllocator: { [weak context] in context?.makeWasmCodeAllocator() }
        ) {
            Task.isCancelled || interrupted()
        }
        namespace = context.installHostNamespace("WebAssembly")
        for name in ["CompileError", "LinkError", "RuntimeError"] {
            context.installHostError(name, on: namespace)
        }
        installModule()
        installInstance()
        installMemory()
        installTable()
        installGlobal()
        installTag()
        installException()
        installFunction()
        installOperations()
        installStreaming("compileStreaming", consume: consumeResponse) { host, args in
            .compile(try host.parseCompileOptions(args.count > 1 ? args[1] : nil))
        }
        installStreaming("instantiateStreaming", consume: consumeResponse) { host, args in
            .instantiate(try args.imports, try host.parseCompileOptions(args.count > 2 ? args[2] : nil))
        }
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

    func prototype(named name: String) -> JSObject? { prototypes[name] }

    func setPrototype(_ prototype: JSObject, named name: String) {
        prototypes[name] = prototype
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
            let bytes = try host.bytes(args.first ?? .undefined)
            let options = try host.parseCompileOptions(args.count > 1 ? args[1] : nil)
            object.hostState = try host.compile(bytes, options: options)
        }
        guard case .object(let constructor) = type.prototype["constructor"] else { return }
        method("exports", on: constructor, length: 1) { host, args in
            let module = try Compiled.require(args.first)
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
            let module = try Compiled.require(args.first)
            return try host.context.makeArray(
                module.module.declarations.imports
                    .filter { !module.options.handles($0) }
                    .map { item in
                        let result = try host.context.makeObject()
                        result["module"] = .string(item.module)
                        result["name"] = .string(item.name)
                        result["kind"] = .string(item.descriptor.name)
                        return .object(result)
                    }
            )
        }
        method("customSections", on: constructor, length: 2) { host, args in
            let module = try Compiled.require(args.first)
            guard args.count >= 2 else { throw JSError.type("The custom section name is required") }
            let name = try host.context.javaScriptString(args[1])
            // A section name is valid UTF-8, so it cannot match a lone surrogate.
            guard name.isWellFormed else { return try host.context.makeArray([]) }
            let sections = module.module.module.customSections(named: name.text)
            return try host.context.makeArray(sections.map { try host.context.makeArrayBuffer(copying: $0) })
        }
    }

    private func installInstance() {
        let type = interface("Instance", length: 1) { host, object, args in
            let module = try Compiled.require(args.first)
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
            let options = try host.parseCompileOptions(args.count > 1 ? args[1] : nil)
            return .boolean(
                (try? host.validate({ try WebAssemblyModule(bytes: bytes).validate() }, options: options))
                    != nil
            )
        }
        method("compile", on: namespace, length: 1) { host, args in
            try host.promise { promise in
                let bytes = try host.bytes(args.first ?? .undefined)
                let options = try host.parseCompileOptions(args.count > 1 ? args[1] : nil)
                try host.enqueue(promise) {
                    try $0.process($0.compile(bytes, options: options), for: .compile(options))
                }
            }
        }
        method("instantiate", on: namespace, length: 1) { host, args in
            try host.promise { promise in
                if let module = try Compiled.from(args.first) {
                    let imports = try args.imports
                    try host.enqueue(promise) { host in
                        .object(try host.wrap("Instance", host.instantiate(module, imports: imports)))
                    }
                } else {
                    let bytes = try host.bytes(args.first ?? .undefined)
                    let imports = try args.imports
                    let options = try host.parseCompileOptions(args.count > 2 ? args[2] : nil)
                    try host.enqueue(promise) {
                        try $0.process(
                            $0.compile(bytes, options: options),
                            for: .instantiate(imports, options)
                        )
                    }
                }
            }
        }
    }

    private enum Operation {
        case compile(CompileOptions)
        case instantiate(JSValue, CompileOptions)

        var options: CompileOptions {
            switch self {
            case .compile(let options), .instantiate(_, let options): options
            }
        }
    }

    private func installStreaming(
        _ name: String,
        consume: @escaping ConsumeResponse,
        operation: @escaping (WebAssemblyHost, [JSValue]) throws -> Operation
    ) {
        method(name, on: namespace, length: 1) { host, args in
            try host.promise { promise in
                guard let source = args.first else { throw JSError.type("A response is required") }
                // Web IDL adopts the source before converting imports. If conversion
                // fails, the queued reaction must leave the response untouched.
                var pending: Operation?
                try host.context.observePromise(source) { [weak host] result in
                    guard let host, let pending else { return }
                    do {
                        let compilation = Compilation()
                        try consume(result.get(), compilation) { [weak host] body in
                            try host?.enqueue(promise) { host in
                                let remaining = try body.get()
                                if !remaining.isEmpty { compilation.append(remaining) }
                                let module = try host.compile(compilation.finish, options: pending.options)
                                return try host.process(module, for: pending)
                            }
                        }
                    } catch {
                        try host.context.reject(promise, because: error)
                    }
                }
                pending = try operation(host, args)
            }
        }
    }

    private func process(_ module: Compiled, for operation: Operation) throws -> JSValue {
        let value = JSValue.object(try wrap("Module", module))
        guard case .instantiate(let imports, _) = operation else { return value }
        let instance = try instantiate(module, imports: imports)
        let result = try context.makeObject()
        result["module"] = value
        result["instance"] = .object(try wrap("Instance", instance))
        return .object(result)
    }

    private func promise(_ start: (JSHostPromise) throws -> Void) throws -> JSValue {
        let promise = try context.makePromise()
        do {
            try start(promise)
        } catch {
            try context.reject(promise, because: error)
        }
        return promise.value
    }

    /// BufferSource copying or response consumption precedes the job that
    /// compiles, reads imports and runs the start function.
    private func enqueue(
        _ promise: JSHostPromise,
        _ operation: @escaping (WebAssemblyHost) throws -> JSValue
    ) throws {
        try context.enqueueMicrotask { [weak self] in
            guard let self else { return }
            do {
                try context.resolve(promise, with: operation(self))
            } catch {
                try context.reject(promise, because: error)
            }
        }
    }

    private func bytes(_ source: JSValue) throws -> [UInt8] {
        try context.bufferSourceBytes(source, operation: "WebAssembly")
    }

    private func compile(_ bytes: [UInt8], options: CompileOptions = CompileOptions()) throws -> Compiled {
        try compile({ try WebAssemblyModule(bytes: bytes).validate() }, options: options)
    }

    private func compile(
        _ validate: () throws -> WebAssemblyValidatedModule,
        options: CompileOptions = CompileOptions()
    ) throws -> Compiled {
        guard allowsCompilation else {
            throw context.hostError(
                "CompileError",
                "Content Security Policy disallows WebAssembly compilation"
            )
        }
        return try self.validate(validate, options: options)
    }

    private func validate(
        _ decode: () throws -> WebAssemblyValidatedModule,
        options: CompileOptions
    ) throws -> Compiled {
        let module: WebAssemblyValidatedModule
        do {
            module = try decode()
        } catch {
            throw context.hostError("CompileError", String(describing: error))
        }
        try validateCompileOptions(module, options: options)
        return Compiled(module, options: options)
    }

    private func instantiate(_ compiled: Compiled, imports: JSValue) throws -> Instance {
        let module = compiled.module
        do {
            let instance = try WebAssemblyInstance(
                module: module,
                execution: execution,
                imports: { item in
                    if let builtin = try resolveBuiltinImport(item, options: compiled.options, in: module) {
                        return builtin
                    }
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
        } catch let thrown as WebAssemblyThrownException {
            throw try jsException(for: thrown.exception)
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
