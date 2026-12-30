/// Addresses in validated code index imported objects first, then definitions.
final class WebAssemblyStorage {
    weak var owner: AnyObject?
    private var limits = WebAssemblyExecutionLimits()
    private var memories: [WebAssemblyMemoryInstance] = []
    private var tables: [WebAssemblyTableInstance] = []
    private var elements: [[WebAssemblyValue]] = []
    private var data: [ArraySlice<UInt8>] = []

    @inline(__always)
    var primaryMemory: WebAssemblyMemoryInstance? { memories.first }

    @inline(__always)
    func memory(at index: UInt32) -> WebAssemblyMemoryInstance { memories[Int(index)] }

    @inline(__always)
    func table(at index: UInt32) -> WebAssemblyTableInstance { tables[Int(index)] }

    func link(
        _ item: WebAssemblyImport,
        value: WebAssemblyExternal,
        limits: WebAssemblyExecutionLimits,
        definitions: [GCType] = []
    ) throws {
        switch (item.descriptor, value) {
        case (.memory(let type), .memory(let memory))
        where type.limits.uses64BitAddresses == memory.uses64BitAddresses
            && type.limits.isShared == memory.isShared
            && type.pageSize == memory.pageSize
            && type.limits.matches(current: memory.pages, maximum: memory.maximum):
            guard memory.byteCount <= limits.memoryByteBudget else {
                throw WebAssemblyLinkError.resourceLimit
            }
            memories.append(memory)
        case (.table(let type), .table(let table))
        where type.element.isNullable == table.nullable
            && definitions.subtype(table.element, type.element.heapType, from: table.definitions)
            && table.definitions.subtype(type.element.heapType, table.element, from: definitions)
            && type.limits.uses64BitAddresses == table.uses64BitAddresses
            && type.limits.matches(current: table.count, maximum: table.maximum):
            guard table.count <= limits.maximumTableElements else { throw WebAssemblyLinkError.resourceLimit }
            tables.append(table)
        default:
            throw WebAssemblyLinkError.incompatibleImport(module: item.module, name: item.name)
        }
    }

    func export(_ descriptor: WebAssemblyExportDescriptor) -> WebAssemblyExternal? {
        switch descriptor {
        case .memory(let index) where index < memories.count: .memory(memories[Int(index)])
        case .table(let index) where index < tables.count: .table(tables[Int(index)].exported)
        default: nil
        }
    }

    func initialize(
        module: WebAssemblyValidatedModule,
        limits: WebAssemblyExecutionLimits,
        budget: WebAssemblyExecutionBudget,
        evaluate: (WebAssemblyConstantExpression) throws -> WebAssemblyValue
    ) throws {
        self.limits = limits
        var bytes = try remainingMemoryBytes(budget: budget)
        guard bytes >= 0 else { throw WebAssemblyLinkError.resourceLimit }
        for memory in module.segments.memories {
            guard memory.limits.minimum <= bytes / memory.pageSize else {
                throw WebAssemblyLinkError.resourceLimit
            }
            bytes -= Int(memory.limits.minimum) * memory.pageSize
            let instance = try WebAssemblyMemoryInstance(
                minimum: Int(memory.limits.minimum),
                maximum: memory.limits.maximum,
                limits: limits,
                uses64BitAddresses: memory.limits.uses64BitAddresses,
                isShared: memory.limits.isShared,
                pageSize: memory.pageSize,
                budget: budget
            )
            memories.append(instance)
        }
        var available = try remainingTableSpace(budget: budget)
        guard available >= 0 else { throw WebAssemblyLinkError.resourceLimit }
        for (table, initializer) in zip(module.segments.tables, module.segments.tableInitializers) {
            try budget.consume()
            guard let minimum = Int(exactly: table.limits.minimum), minimum <= available else {
                throw WebAssemblyLinkError.resourceLimit
            }
            available -= minimum
            let instance = try WebAssemblyTableInstance(
                element: table.element.heapType,
                minimum: minimum,
                maximum: table.limits.maximum,
                limits: limits,
                uses64BitAddresses: table.limits.uses64BitAddresses,
                owner: owner,
                definitions: module.declarations.definitions,
                nullable: table.element.isNullable,
                initial: try initializer.map(evaluate),
                budget: budget
            )
            tables.append(instance)
        }
        for segment in module.segments.elements {
            try budget.consume()
            var values: [WebAssemblyValue] = []
            try budget.transfer(segment.initializers.count, chunkSize: 256) { range in
                for expression in segment.initializers[range] {
                    values.append(try evaluate(expression).forStorage(in: owner))
                }
            }
            switch segment.mode {
            case .active(let table, let offset):
                let destination = try evaluate(offset).address()
                try tables[Int(table)].copy(
                    to: destination,
                    from: 0,
                    size: values.count,
                    count: values.count,
                    budget: budget
                ) { values[$0] }
                elements.append([])
            case .declared: elements.append([])
            case .passive: elements.append(values)
            }
        }
        for segment in module.segments.data {
            try budget.consume()
            let bytes = module.module.bytes[segment.byteRange]
            switch segment.mode {
            case .active(let memory, let offset):
                try memories[Int(memory)].initialize(
                    at: evaluate(offset).address(),
                    from: bytes,
                    source: 0,
                    count: bytes.count,
                    budget: budget
                )
                data.append([])
            case .passive: data.append(bytes)
            }
        }
    }

    // Imports can alias a resource and another instance can grow it between calls.
    private func remainingCapacity<Resource: AnyObject>(
        _ resources: [Resource],
        limit: Int,
        budget: WebAssemblyExecutionBudget,
        size: (Resource) -> Int
    ) throws -> Int {
        var remaining = limit
        var seen: Set<ObjectIdentifier> = []
        try budget.transfer(resources.count, chunkSize: 256) { range in
            for resource in resources[range] where seen.insert(ObjectIdentifier(resource)).inserted {
                let used = size(resource)
                remaining = remaining >= used ? remaining - used : -1
            }
        }
        return remaining
    }

    private func remainingMemoryBytes(budget: WebAssemblyExecutionBudget) throws -> Int {
        if memories.count == 1 { return limits.memoryByteBudget - memories[0].byteCount }
        return try remainingCapacity(memories, limit: limits.memoryByteBudget, budget: budget) {
            $0.byteCount
        }
    }

    private func remainingTableSpace(budget: WebAssemblyExecutionBudget) throws -> Int {
        try remainingCapacity(tables, limit: limits.maximumTableElements, budget: budget) { $0.count }
    }

    func indirectFunction(
        table: UInt32,
        index: Int,
        type: WebAssemblyFunctionType,
        expected: UInt32? = nil,
        declarations: WebAssemblyDeclarations? = nil
    ) throws -> WebAssemblyFunction {
        let value = try tables[Int(table)].get(index)
        guard case .function(let function?) = value else { throw WebAssemblyTrap.uninitializedElement }
        if let expected, let declarations {
            guard function.matches(expected, in: declarations) else {
                throw WebAssemblyTrap.indirectCallTypeMismatch
            }
        } else if type != function.type {
            throw WebAssemblyTrap.indirectCallTypeMismatch
        }
        return function
    }

    func execute(
        _ instruction: WebAssemblyInstruction,
        stack: inout [WebAssemblyValue],
        budget: WebAssemblyExecutionBudget
    ) throws {
        switch instruction {
        case .vectorMemory(let opcode, let offset, let lane, let index):
            try memories[Int(index)].vectorAccess(opcode, offset: offset, lane: lane, stack: &stack)
        case .atomic(let opcode, let offset, let index):
            if opcode == 0x03 { return }
            try memories[Int(index)].atomicAccess(opcode, offset: offset, stack: &stack)
        case .memoryAccess(let opcode, let offset, let index):
            try memories[Int(index)].access(opcode, offset: offset, stack: &stack)
        case .memorySize(let index):
            stack.append(.size(memories[Int(index)].pages, wide: memories[Int(index)].uses64BitAddresses))
        case .memoryGrow(let index):
            let delta = try stack.popAddress()
            let memory = memories[Int(index)]
            let available = try remainingMemoryBytes(budget: budget)
            let result =
                available < 0
                ? -1
                : try memory.grow(
                    delta,
                    limit: memory.pages + available / memory.pageSize,
                    budget: budget
                )
            stack.append(.size(result, wide: memory.uses64BitAddresses))
        case .memoryInit(let index, let memory):
            let count = try stack.popAddress()
            let source = try stack.popAddress()
            try memories[Int(memory)].initialize(
                at: stack.popAddress(),
                from: data[Int(index)],
                source: source,
                count: count,
                budget: budget
            )
        case .dataDrop(let index):
            data[Int(index)] = []
        case .memoryCopy(let index, let other):
            let count = try stack.popAddress()
            let source = try stack.popAddress()
            try memories[Int(index)].copy(
                to: stack.popAddress(),
                from: source,
                sourceMemory: memories[Int(other)],
                count: count,
                budget: budget
            )
        case .memoryFill(let index):
            let count = try stack.popAddress()
            let byte = UInt8(truncatingIfNeeded: try stack.popI32())
            try memories[Int(index)].fill(at: stack.popAddress(), byte: byte, count: count, budget: budget)
        case .tableGet(let index):
            let address = try stack.popAddress()
            stack.append(try tables[Int(index)].get(address))
        case .tableSet(let index):
            let value = try stack.popReference()
            try tables[Int(index)].set(stack.popAddress(), to: value)
        case .tableSize(let index):
            stack.append(.size(tables[Int(index)].count, wide: tables[Int(index)].uses64BitAddresses))
        case .tableGrow(let index):
            let delta = try stack.popAddress()
            let value = try stack.popReference()
            if delta > 0, try delta > remainingTableSpace(budget: budget) {
                stack.append(.size(-1, wide: tables[Int(index)].uses64BitAddresses))
            } else {
                let old = try tables[Int(index)].grow(delta, value: value, budget: budget)
                stack.append(
                    .size(
                        old == -1 && delta != 0 ? -1 : Int(UInt32(bitPattern: old)),
                        wide: tables[Int(index)].uses64BitAddresses
                    )
                )
            }
        case .tableFill(let index):
            let count = try stack.popAddress()
            let value = try stack.popReference()
            try tables[Int(index)].fill(at: stack.popAddress(), value: value, count: count, budget: budget)
        case .tableInit(let element, let table):
            let count = try stack.popAddress()
            let source = try stack.popAddress()
            let values = elements[Int(element)]
            try tables[Int(table)].copy(
                to: stack.popAddress(),
                from: source,
                size: values.count,
                count: count,
                budget: budget
            ) { values[$0] }
        case .elementDrop(let index):
            elements[Int(index)] = []
        case .tableCopy(let destination, let source):
            let count = try stack.popAddress()
            let offset = try stack.popAddress()
            try tables[Int(destination)].copy(
                to: stack.popAddress(),
                from: tables[Int(source)],
                at: offset,
                count: count,
                budget: budget
            )
        default: throw WebAssemblyTrap.typeMismatch
        }
    }
}

extension WebAssemblyStorage {
    func arrayValues(
        _ op: GCOperation,
        field: GCField,
        source: Int,
        count: Int,
        budget: WebAssemblyExecutionBudget
    ) throws -> [WebAssemblyValue] {
        var result: [WebAssemblyValue] = []
        let segment = Int(op.auxiliary)
        if let width = field.width {
            let bytes = data[segment]
            try checkRange(source, count: count * width, size: bytes.count, trap: .memoryOutOfBounds)
            try budget.transfer(count, chunkSize: 256) { range in
                for i in range {
                    let start = bytes.startIndex + source + i * width
                    var bits: UInt128 = 0
                    for j in 0..<width { bits |= UInt128(bytes[start + j]) << (j * 8) }
                    switch field.value {
                    case .i32: result.append(.i32(Int32(truncatingIfNeeded: bits)))
                    case .i64: result.append(.i64(Int64(truncatingIfNeeded: bits)))
                    case .f32: result.append(.f32(UInt32(truncatingIfNeeded: bits)))
                    case .f64: result.append(.f64(UInt64(truncatingIfNeeded: bits)))
                    case .v128: result.append(.v128(bits))
                    default: throw WebAssemblyTrap.typeMismatch
                    }
                }
            }
        } else {
            let values = elements[segment]
            try checkRange(source, count: count, size: values.count, trap: .tableOutOfBounds)
            try budget.transfer(count, chunkSize: 256) { range in
                for i in range { result.append(values[source + i].resolved) }
            }
        }
        return result
    }
}
