/// A single-threaded instance. Guest calls share the outer invocation's budget.
public final class WebAssemblyInstance {
    public let module: WebAssemblyValidatedModule
    let storage = WebAssemblyStorage()
    let limits: WebAssemblyExecutionLimits
    let scalarLoops: ScalarLoopCache?
    private let execution: WebAssemblyExecutionContext
    private var tags: [WebAssemblyTag] = []
    private var importedFunctions: [WebAssemblyFunction] = []
    var importedFunctionCount: Int { importedFunctions.count }
    private(set) var globals: [WebAssemblyGlobalInstance] = []
    private(set) var directCallTable: UnsafeMutablePointer<DirectCallEntry>?
    private(set) var directCallCount = 0

    deinit {
        directCallTable?.deallocate()
    }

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
        scalarLoops = limits.fuel == nil ? execution.makeCodeAllocator().map(ScalarLoopCache.init) : nil
        storage.owner = self
        guard limits.maximumCallDepth >= 0, limits.maximumStackValues >= 0,
            limits.maximumMemoryPages >= 0, limits.maximumTableElements >= 0, (limits.fuel ?? 0) >= 0
        else { throw WebAssemblyLinkError.resourceLimit }

        let isOutermost = execution.isOutermost
        do {
            try execution.withBudget { try instantiate(imports: imports, budget: $0) }
        } catch is WebAssemblyThrownException where isOutermost && !execution.propagatesExceptions {
            throw WebAssemblyTrap.unhandledException
        }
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
            where tag.matches(index, in: module.declarations):
                tags.append(tag)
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
            tags.append(WebAssemblyTag(typeIndex: index, in: module.declarations))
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
        buildDirectCallTable()
        if let start = module.segments.startFunctionIndex {
            _ = try invoke(function(start), arguments: [])
        }
    }

    private func buildDirectCallTable() {
        let importedCount = importedFunctions.count
        let definedCount = module.functions.count
        let total = importedCount + definedCount
        guard total > 0 else { return }
        let table = UnsafeMutablePointer<DirectCallEntry>.allocate(capacity: total)
        let declarations = module.declarations
        for i in 0..<importedCount {
            let fn = importedFunctions[i]
            if case .guest(let targetInstance, let targetIndex) = fn.body {
                let targetBody = targetInstance.module.functions[targetIndex]
                let compiled = targetBody.compiled
                let type = targetInstance.definedFunctionType(at: targetIndex)
                var flags: UInt8 = 0
                if targetInstance === self { flags |= DirectCallEntry.sameInstanceFlag }
                if compiled.hasNonScalarLocals { flags |= DirectCallEntry.nonScalarLocalsFlag }
                table[i] = DirectCallEntry(
                    compiled: Unmanaged.passUnretained(compiled),
                    code: compiled.base,
                    paramCount: type.parameters.count,
                    resultCount: type.results.count,
                    localCount: compiled.localCount,
                    referencedLocalCount: compiled.referencedLocalCount,
                    localFuelCost: compiled.localFuelCost,
                    maxOperandDepth: compiled.maxOperandDepth,
                    maxLabelDepth: compiled.maxLabelDepth,
                    functionIndex: targetIndex,
                    flags: flags
                )
            } else {
                table[i] = DirectCallEntry.hostPlaceholder(index: i)
            }
        }
        for j in 0..<definedCount {
            let compiled = module.functions[j].compiled
            let type = declarations.functionTypes[Int(declarations.definedFunctionTypeIndices[j])]
            var flags: UInt8 = DirectCallEntry.sameInstanceFlag
            if compiled.hasNonScalarLocals { flags |= DirectCallEntry.nonScalarLocalsFlag }
            table[importedCount + j] = DirectCallEntry(
                compiled: Unmanaged.passUnretained(compiled),
                code: compiled.base,
                paramCount: type.parameters.count,
                resultCount: type.results.count,
                localCount: compiled.localCount,
                referencedLocalCount: compiled.referencedLocalCount,
                localFuelCost: compiled.localFuelCost,
                maxOperandDepth: compiled.maxOperandDepth,
                maxLabelDepth: compiled.maxLabelDepth,
                functionIndex: j,
                flags: flags
            )
        }
        directCallTable = table
        directCallCount = total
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

    func tag(_ index: UInt32) -> WebAssemblyTag { tags[Int(index)] }

    func invoke(
        _ function: WebAssemblyFunction,
        arguments: [WebAssemblyValue]
    ) throws -> [WebAssemblyValue] {
        guard arguments.elementsEqual(function.type.parameters, by: function.accepts(_:as:)) else {
            throw WebAssemblyTrap.typeMismatch
        }
        let isOutermost = execution.isOutermost
        do {
            return try execution.withBudget { budget in
                var interpreter = WebAssemblyInterpreter(limits: limits, budget: budget)
                return try interpreter.run(function, arguments: arguments)
            }
        } catch is WebAssemblyThrownException where isOutermost && !execution.propagatesExceptions {
            throw WebAssemblyTrap.unhandledException
        }
    }

    func function(_ index: UInt32) -> WebAssemblyFunction {
        if index < importedFunctions.count { return importedFunctions[Int(index)] }
        return WebAssemblyFunction(instance: self, index: Int(index) - importedFunctions.count)
    }

    @inline(__always)
    func resolveCall(_ index: UInt32) -> (
        instance: WebAssemblyInstance, functionIndex: Int, host: WebAssemblyFunction?
    ) {
        let i = Int(index)
        if i < importedFunctions.count {
            let imported = importedFunctions[i]
            if case .guest(let targetInstance, let targetIndex) = imported.body {
                return (targetInstance, targetIndex, nil)
            }
            return (self, 0, imported)
        }
        return (self, i - importedFunctions.count, nil)
    }

    @inline(__always)
    func definedFunctionType(at index: Int) -> WebAssemblyFunctionType {
        let declarations = module.declarations
        return declarations.functionTypes[Int(declarations.definedFunctionTypeIndices[index])]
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
