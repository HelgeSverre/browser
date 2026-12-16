/// A single-threaded instance. Each public invocation starts a fresh budget.
/// Calls between guest functions, even across instances, share the caller's budget.
public final class WebAssemblyInstance {
    public let module: WebAssemblyValidatedModule
    let limits: WebAssemblyExecutionLimits
    private let isCancelled: () -> Bool
    private var importedFunctions: [WebAssemblyFunction] = []
    private(set) var globals: [WebAssemblyGlobalInstance] = []

    public init(
        module: WebAssemblyValidatedModule,
        limits: WebAssemblyExecutionLimits = .init(),
        isCancelled: @escaping () -> Bool = { Task.isCancelled },
        imports: (WebAssemblyImport) throws -> WebAssemblyExternal? = { _ in nil }
    ) throws {
        self.module = module
        self.limits = limits
        self.isCancelled = isCancelled
        guard limits.maximumCallDepth >= 0, limits.maximumStackValues >= 0,
            limits.maximumMemoryPages >= 0, limits.maximumTableElements >= 0, limits.fuel >= 0
        else { throw WebAssemblyLinkError.resourceLimit }

        var budget = makeBudget()
        try budget.consume(0)
        for item in module.declarations.imports {
            try budget.consume()
            guard let value = try imports(item) else {
                throw WebAssemblyLinkError.missingImport(module: item.module, name: item.name)
            }
            switch (item.descriptor, value) {
            case (.function(let index), .function(let function))
            where module.declarations.functionTypes[Int(index)] == function.type:
                importedFunctions.append(function)
            case (.global(let type), .global(let global)) where type == global.type:
                globals.append(global)
            default:
                throw WebAssemblyLinkError.incompatibleImport(module: item.module, name: item.name)
            }
        }
        for global in module.segments.globals {
            try budget.consume()
            let value = evaluate(global.initializer)
            globals.append(.init(value, mutable: global.type.isMutable, owner: self))
        }
        let segments = module.segments
        guard segments.memories.isEmpty, segments.tables.isEmpty,
            segments.elements.isEmpty, segments.data.isEmpty
        else { throw WebAssemblyLinkError.unsupportedStorage }
        if let start = segments.startFunctionIndex {
            _ = try invoke(function(start), arguments: [], budget: budget)
        }
    }

    public func export(_ name: String) -> WebAssemblyExternal? {
        let declaration = module.declarations.exports.first { $0.name.utf8.elementsEqual(name.utf8) }
        switch declaration?.descriptor {
        case .function(let index): return .function(function(index))
        case .global(let index): return .global(globals[Int(index)].exported)
        default: return nil
        }
    }

    public func call(_ name: String, arguments: [WebAssemblyValue] = []) throws -> [WebAssemblyValue] {
        guard case .function(let target) = export(name) else {
            throw WebAssemblyLinkError.missingFunction(name)
        }
        return try invoke(target, arguments: arguments, budget: makeBudget())
    }

    private func makeBudget() -> WebAssemblyExecutionBudget {
        WebAssemblyExecutionBudget(fuel: limits.fuel, isCancelled: isCancelled)
    }

    func invoke(
        _ function: WebAssemblyFunction,
        arguments: [WebAssemblyValue],
        budget: WebAssemblyExecutionBudget? = nil
    ) throws -> [WebAssemblyValue] {
        guard arguments.lazy.map(\.type).elementsEqual(function.type.parameters) else {
            throw WebAssemblyTrap.typeMismatch
        }
        var interpreter = WebAssemblyInterpreter(limits: limits, budget: budget ?? makeBudget())
        return try interpreter.run(function, arguments: arguments)
    }

    func function(_ index: UInt32) -> WebAssemblyFunction {
        if index < importedFunctions.count { return importedFunctions[Int(index)] }
        return WebAssemblyFunction(instance: self, index: Int(index) - importedFunctions.count)
    }

    func evaluate(_ expression: WebAssemblyConstantExpression) -> WebAssemblyValue {
        switch expression {
        case .i32(let value): .i32(value)
        case .i64(let value): .i64(value)
        case .f32(let bits): .f32(bits)
        case .f64(let bits): .f64(bits)
        case .globalGet(let index): globals[Int(index)].value
        case .refNull(let heap): heap == .function ? .function(nil) : .external(nil)
        case .refFunction(let index): .function(function(index))
        }
    }
}
