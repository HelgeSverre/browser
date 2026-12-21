/// Addresses in validated code index imported objects first, then definitions.
final class WebAssemblyStorage {
    weak var owner: AnyObject?
    private var limits = WebAssemblyExecutionLimits()
    private var memories: [WebAssemblyMemoryInstance] = []
    private var tables: [WebAssemblyTableInstance] = []
    private var elements: [[WebAssemblyValue]] = []
    private var data: [ArraySlice<UInt8>] = []

    func link(
        _ item: WebAssemblyImport,
        value: WebAssemblyExternal,
        limits: WebAssemblyExecutionLimits
    ) throws {
        switch (item.descriptor, value) {
        case (.memory(let type), .memory(let memory))
        where type.limits.matches(current: memory.pages, maximum: memory.maximum):
            guard memory.pages <= limits.maximumMemoryPages else { throw WebAssemblyLinkError.resourceLimit }
            memories.append(memory)
        case (.table(let type), .table(let table))
        where type.element.heapType == table.element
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
        var pages = try remainingMemoryPages(budget: budget)
        guard pages >= 0 else { throw WebAssemblyLinkError.resourceLimit }
        for memory in module.segments.memories {
            guard memory.limits.minimum <= pages else { throw WebAssemblyLinkError.resourceLimit }
            pages -= Int(memory.limits.minimum)
            let instance = try WebAssemblyMemoryInstance(
                minimum: Int(memory.limits.minimum),
                maximum: memory.limits.maximum.map(Int.init),
                limits: limits,
                budget: budget
            )
            memories.append(instance)
        }
        var available = try remainingTableSpace(budget: budget)
        guard available >= 0 else { throw WebAssemblyLinkError.resourceLimit }
        for table in module.segments.tables {
            try budget.consume()
            let minimum = Int(table.limits.minimum)
            guard minimum <= available else { throw WebAssemblyLinkError.resourceLimit }
            available -= minimum
            let instance = try WebAssemblyTableInstance(
                element: table.element.heapType,
                minimum: minimum,
                maximum: table.limits.maximum.map(Int.init),
                limits: limits,
                owner: owner,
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
                let destination = try address(evaluate(offset))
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
                    at: address(evaluate(offset)),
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

    private func address(_ value: WebAssemblyValue) throws -> Int {
        guard case .i32(let offset) = value else { throw WebAssemblyTrap.typeMismatch }
        return Int(UInt32(bitPattern: offset))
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
                remaining -= size(resource)
            }
        }
        return remaining
    }

    private func remainingMemoryPages(budget: WebAssemblyExecutionBudget) throws -> Int {
        if memories.count == 1 { return limits.maximumMemoryPages - memories[0].pages }
        return try remainingCapacity(memories, limit: limits.maximumMemoryPages, budget: budget) { $0.pages }
    }

    private func remainingTableSpace(budget: WebAssemblyExecutionBudget) throws -> Int {
        try remainingCapacity(tables, limit: limits.maximumTableElements, budget: budget) { $0.count }
    }

    func indirectFunction(
        table: UInt32,
        index: Int32,
        type: WebAssemblyFunctionType
    ) throws -> WebAssemblyFunction {
        let value = try tables[Int(table)].get(Int(UInt32(bitPattern: index)))
        guard case .function(let function?) = value else { throw WebAssemblyTrap.uninitializedElement }
        guard type == function.type else { throw WebAssemblyTrap.indirectCallTypeMismatch }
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
        case .memoryAccess(let opcode, let offset, let index):
            try memories[Int(index)].access(opcode, offset: offset, stack: &stack)
        case .memorySize(let index):
            stack.append(.i32(Int32(memories[Int(index)].pages)))
        case .memoryGrow(let index):
            let delta = try stack.popAddress()
            let memory = memories[Int(index)]
            let available = try remainingMemoryPages(budget: budget)
            let result = try memory.grow(delta, limit: memory.pages + available, budget: budget)
            stack.append(.i32(result))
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
            stack.append(.i32(Int32(truncatingIfNeeded: tables[Int(index)].count)))
        case .tableGrow(let index):
            let delta = try stack.popAddress()
            let value = try stack.popReference()
            if delta > 0, try delta > remainingTableSpace(budget: budget) {
                stack.append(.i32(-1))
            } else {
                let old = try tables[Int(index)].grow(delta, value: value, budget: budget)
                stack.append(.i32(old))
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
