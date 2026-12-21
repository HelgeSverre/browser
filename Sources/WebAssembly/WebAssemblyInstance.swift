/// A single-threaded instance. Guest calls share the outer invocation's budget.
public final class WebAssemblyInstance {
    public let module: WebAssemblyValidatedModule
    let storage = WebAssemblyStorage()
    let limits: WebAssemblyExecutionLimits
    private let execution: WebAssemblyExecutionContext
    private var tags: [WebAssemblyTag] = []
    private var importedFunctions: [WebAssemblyFunction] = []
    private(set) var globals: [WebAssemblyGlobalInstance] = []

    public convenience init(
        module: WebAssemblyValidatedModule,
        limits: WebAssemblyExecutionLimits = .init(),
        isCancelled: @escaping () -> Bool = { Task.isCancelled },
        imports: (WebAssemblyImport) throws -> WebAssemblyExternal? = { _ in nil }
    ) throws {
        try self.init(
            module: module,
            execution: WebAssemblyExecutionContext(limits: limits, isCancelled: isCancelled),
            imports: imports
        )
    }

    package init(
        module: WebAssemblyValidatedModule,
        execution: WebAssemblyExecutionContext,
        imports: (WebAssemblyImport) throws -> WebAssemblyExternal?
    ) throws {
        self.module = module
        self.execution = execution
        limits = execution.limits
        storage.owner = self
        guard limits.maximumCallDepth >= 0, limits.maximumStackValues >= 0,
            limits.maximumMemoryPages >= 0, limits.maximumTableElements >= 0, (limits.fuel ?? 0) >= 0
        else { throw WebAssemblyLinkError.resourceLimit }

        try execution.withBudget { try instantiate(imports: imports, budget: $0) }
    }

    private func instantiate(
        imports: (WebAssemblyImport) throws -> WebAssemblyExternal?,
        budget: WebAssemblyExecutionBudget
    ) throws {
        try budget.consume(0)
        for item in module.declarations.imports {
            try budget.consume()
            guard let value = try imports(item) else {
                throw WebAssemblyLinkError.missingImport(module: item.module, name: item.name)
            }
            switch (item.descriptor, value) {
            case (.function(let index), .function(let function))
            where function.matches(index, in: module.declarations):
                importedFunctions.append(function)
            case (.global(let type), .global(let global))
            where type.isMutable == global.type.isMutable
                && module.declarations.definitions.accepts(
                    type.value,
                    global.type.value,
                    from: global.definitions
                )
                && (!type.isMutable
                    || global.definitions.accepts(
                        global.type.value,
                        type.value,
                        from: module.declarations.definitions
                    )):
                globals.append(global)
            case (.tag(let index), .tag(let tag))
            where tag.parameters == module.declarations.functionTypes[Int(index)].parameters: tags.append(tag)
            case (.memory, _), (.table, _):
                try storage.link(
                    item,
                    value: value,
                    limits: limits,
                    definitions: module.declarations.definitions
                )
            default:
                throw WebAssemblyLinkError.incompatibleImport(module: item.module, name: item.name)
            }
        }
        for index in module.segments.tagTypes {
            try budget.consume()
            tags.append(WebAssemblyTag(parameters: module.declarations.functionTypes[Int(index)].parameters))
        }
        for global in module.segments.globals {
            try budget.consume()
            let value = try evaluate(global.initializer, budget: budget)
            globals.append(
                .init(value, mutable: global.type.isMutable, owner: self, declared: global.type.value)
            )
        }
        try storage.initialize(
            module: module,
            limits: limits,
            budget: budget,
            evaluate: { try evaluate($0, budget: budget) }
        )
        if let start = module.segments.startFunctionIndex {
            _ = try invoke(function(start), arguments: [])
        }
    }

    public func export(_ name: String) -> WebAssemblyExternal? {
        guard
            let declaration = module.declarations.exports.first(where: {
                $0.name.utf8.elementsEqual(name.utf8)
            })
        else { return nil }
        return external(for: declaration.descriptor)
    }

    /// Enumerate the validated declarations once when creating a host exports object.
    package func mapExports<Result>(
        _ transform: (WebAssemblyExport, WebAssemblyExternal) throws -> Result
    ) throws -> [Result] {
        try module.declarations.exports.map { item in
            guard let value = external(for: item.descriptor) else { throw WebAssemblyLinkError.resourceLimit }
            return try transform(item, value)
        }
    }

    private func external(for descriptor: WebAssemblyExportDescriptor) -> WebAssemblyExternal? {
        switch descriptor {
        case .function(let index): return .function(function(index))
        case .tag(let index): return .tag(tags[Int(index)])
        case .global(let index): return .global(globals[Int(index)].exported)
        default: return storage.export(descriptor)
        }
    }

    public func call(_ name: String, arguments: [WebAssemblyValue] = []) throws -> [WebAssemblyValue] {
        guard case .function(let target) = export(name) else {
            throw WebAssemblyLinkError.missingFunction(name)
        }
        return try invoke(target, arguments: arguments)
    }

    func invoke(
        _ function: WebAssemblyFunction,
        arguments: [WebAssemblyValue]
    ) throws -> [WebAssemblyValue] {
        guard
            arguments.elementsEqual(
                function.type.parameters,
                by: { $0.matches($1, in: module.declarations.definitions) }
            )
        else {
            throw WebAssemblyTrap.typeMismatch
        }
        return try execution.withBudget { budget in
            var interpreter = WebAssemblyInterpreter(limits: limits, budget: budget)
            return try interpreter.run(function, arguments: arguments)
        }
    }

    func function(_ index: UInt32) -> WebAssemblyFunction {
        if index < importedFunctions.count { return importedFunctions[Int(index)] }
        return WebAssemblyFunction(instance: self, index: Int(index) - importedFunctions.count)
    }

    func evaluate(_ expression: WebAssemblyConstantExpression, budget: WebAssemblyExecutionBudget) throws
        -> WebAssemblyValue
    {
        if case .gc(let op) = expression {
            var stack: [WebAssemblyValue] = []
            try stack.gc(op, instance: self, budget: budget)
            return stack[0]
        }
        if case .arithmetic(let terms) = expression {
            var stack: [WebAssemblyValue] = []
            for term in terms {
                try budget.step()
                if case .binary(let opcode) = term {
                    try stack.numeric(opcode)
                } else if case .gc(let op) = term {
                    try stack.gc(op, instance: self, budget: budget)
                } else {
                    guard stack.count < limits.maximumStackValues else { throw WebAssemblyTrap.stackOverflow }
                    stack.append(try evaluate(term, budget: budget))
                }
            }
            return stack[0]
        }
        return switch expression {
        case .gc, .binary, .arithmetic: throw WebAssemblyTrap.typeMismatch
        case .i32(let value): .i32(value)
        case .i64(let value): .i64(value)
        case .f32(let bits): .f32(bits)
        case .f64(let bits): .f64(bits)
        case .v128(let bits): .v128(bits)
        case .globalGet(let index): globals[Int(index)].value
        case .refNull(let heap): .null(heap, types: module.declarations.definitions)
        case .refFunction(let index): .function(function(index))
        }
    }
}
