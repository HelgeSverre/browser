import Testing

@testable import WebAssembly

@Suite("WebAssembly memories and tables")
struct WebAssemblyStorageTests {
    @Test("vector and bulk operations select independent memories and share the page budget")
    func indexedMemory() throws {
        // Splat 7 in memory 1, copy one byte to memory 0 and read from both.
        let body: [UInt8] = [
            0, 0x41, 0, 0x41, 7, 0xfd, 15, 0xfd, 11, 64, 1, 0,
            0x41, 1, 0x41, 3, 0x41, 1, 0xfc, 10, 0, 1,
            0x41, 0, 0x28, 0, 0,
            0x41, 0, 0xfd, 0, 64, 1, 0, 0xfd, 22, 15, 11,
        ]
        let module = try wasmTestModule([
            (1, [1, 96, 0, 2, 127, 127]), (3, [1, 0]), (5, [2, 0, 1, 0, 1]),
            (7, [1, 1, 102, 0, 0]), (10, wasmCode([body])),
        ])
        #expect(try WebAssemblyInstance(module: module).call("f") == [.i32(7 << 8), .i32(7)])
        #expect(throws: WebAssemblyLinkError.resourceLimit) {
            try makeStorage(memory: [2, 0, 1, 0, 1], limits: .init(maximumMemoryPages: 1))
        }
        let vm = try makeStorage(memory: [2, 0, 1, 0, 1], limits: .init(maximumMemoryPages: 3))
        #expect(try run(vm, .memoryGrow(1), [.i32(1)]) == [.i32(1)])
        #expect(try run(vm, .memoryGrow(0), [.i32(1)]) == [.i32(-1)])
        #expect(try run(vm, .memorySize(1)) == [.i32(2)])
    }

    @Test("mixed memories use the smaller copy length type and never wrap wide addresses")
    func wideAddresses() throws {
        let body: [UInt8] = [
            0, 0x42, 2, 0x41, 19, 0x3a, 0, 0, 0x41, 0, 0x42, 2, 0x41, 1, 0xfc, 10, 1, 0, 0x41, 0, 0x2d, 64, 1,
            0, 0x3f, 0, 11,
        ]

        let module = try wasmTestModule([
            (1, [1, 96, 0, 2, 127, 126]), (3, [1, 0]), (5, [2, 4, 1, 0, 1]), (7, [1, 1, 102, 0, 0]),
            (10, wasmCode([body])),
        ])
        #expect(try WebAssemblyInstance(module: module).call("f") == [.i32(19), .i64(1)])
        let vm = try makeStorage(table: [1, 0x70, 5, 1] + unsignedLEB(.max), memory: [1, 4, 1])
        #expect(try run(vm, .tableSize(0)) == [.i64(1)])
        #expect(try run(vm, .memoryGrow(0), [.i64(-1)]) == [.i64(-1)])
        #expect(throws: WebAssemblyTrap.tableOutOfBounds) { try run(vm, .tableGet(0), [.i64(1 << 32)]) }
        for offset: UInt64 in [1, .max] {
            #expect(throws: WebAssemblyTrap.memoryOutOfBounds) {
                try run(vm, .memoryAccess(opcode: 0x28, offset: offset), [.i64(-1)])
            }
        }
    }

    @Test("unaligned stores preserve little-endian bits and narrow loads extend their result")
    func memoryAccess() throws {
        let vm = try makeStorage(memory: [1, 0, 1])
        let cases: [(UInt8, WebAssemblyValue, UInt8, WebAssemblyValue)] = [
            (0x36, .i32(-2), 0x28, .i32(-2)),
            (0x37, .i64(-3), 0x29, .i64(-3)),
            (0x38, .f32(0xffc0_0001), 0x2a, .f32(0xffc0_0001)),
            (0x39, .f64(1 << 63), 0x2b, .f64(1 << 63)),
            (0x3a, .i32(0x1ff), 0x2c, .i32(-1)),
            (0x3a, .i32(-1), 0x2d, .i32(255)),
            (0x3b, .i32(65534), 0x2e, .i32(-2)),
            (0x3b, .i32(-2), 0x2f, .i32(65534)),
            (0x3c, .i64(255), 0x30, .i64(-1)),
            (0x3c, .i64(-1), 0x31, .i64(255)),
            (0x3d, .i64(65535), 0x32, .i64(-1)),
            (0x3d, .i64(-1), 0x33, .i64(65535)),
            (0x3e, .i64(0x8000_0000), 0x34, .i64(-2_147_483_648)),
            (0x3e, .i64(-1), 0x35, .i64(4_294_967_295)),
        ]
        for (store, value, load, result) in cases {
            try run(vm, .memoryAccess(opcode: store, offset: 2), [.i32(1), value])
            #expect(try run(vm, .memoryAccess(opcode: load, offset: 0), [.i32(3)]) == [result])
        }
        try run(vm, .memoryAccess(opcode: 0x36, offset: 0), [.i32(65532), .i32(0x1234_5678)])
        let memory = try exportedMemory(vm)
        #expect(try memory.read(at: 65532, count: 4) == [0x78, 0x56, 0x34, 0x12])
        let high = UInt128(0x1234_5678) << 96
        let lane = WebAssemblyInstruction.vectorMemory(opcode: 0x56, offset: 0, lane: 3)
        #expect(try run(vm, lane, [.i32(65532), .v128(7)]) == [.v128(high | 7)])
        #expect(throws: WebAssemblyTrap.memoryOutOfBounds) {
            try run(vm, .vectorMemory(opcode: 11, offset: 0, lane: 0), [.i32(65532), .v128(0)])
        }
        #expect(try memory.read(at: 65532, count: 4) == [0x78, 0x56, 0x34, 0x12])
        for (index, offset) in [(65533, 0), (-1, 1), (1, UInt32.max)] {
            #expect(throws: WebAssemblyTrap.memoryOutOfBounds) {
                try run(
                    vm,
                    .memoryAccess(opcode: 0x36, offset: UInt64(offset)),
                    [.i32(Int32(index)), .i32(0)]
                )
            }
        }
        #expect(try memory.read(at: 65532, count: 4) == [0x78, 0x56, 0x34, 0x12])
    }

    @Test("active data is dropped and passive data can be copied until explicitly dropped")
    func dataSegments() throws {
        let vm = try makeStorage(
            memory: [1, 0, 1],
            data: [
                2, 0, 0x41, 1, 0x0b, 2, 4, 5,
                1, 3, 6, 7, 8,
            ]
        )
        let memory = try exportedMemory(vm)
        try run(vm, .memoryInit(1), [.i32(3), .i32(1), .i32(2)])
        #expect(try memory.read(at: 0, count: 5) == [0, 4, 5, 7, 8])
        try run(vm, .dataDrop(1))
        for index: UInt32 in [0, 1] {
            try run(vm, .memoryInit(index), [.i32(65536), .i32(0), .i32(0)])
            for (source, length): (Int32, Int32) in [(0, 1), (1, 0)] {
                #expect(throws: WebAssemblyTrap.memoryOutOfBounds) {
                    try run(vm, .memoryInit(index), [.i32(0), .i32(source), .i32(length)])
                }
            }
        }
        #expect(throws: WebAssemblyTrap.memoryOutOfBounds) {
            try makeStorage(memory: [1, 0, 0], data: [1, 0, 0x41, 1, 0x0b, 0])
        }
    }

    @Test("overlapping copies in either direction check the entire range before writing")
    func memoryCopy() throws {
        let vm = try makeStorage(memory: [1, 0, 1])
        let memory = try exportedMemory(vm)
        let original = (0..<9000).map { UInt8(truncatingIfNeeded: $0) }
        try memory.write(original, at: 0)
        try run(vm, .memoryCopy(destination: 0, source: 0), [.i32(3), .i32(0), .i32(9000)])
        try run(vm, .memoryCopy(destination: 0, source: 0), [.i32(1), .i32(3), .i32(9000)])
        #expect(try memory.read(at: 1, count: original.count) == original)
        try run(vm, .memoryFill(0), [.i32(65534), .i32(257), .i32(2)])
        for (destination, source, count): (Int32, Int32, Int32) in [
            (65535, 0, 2), (0, 65535, 2), (65537, 0, 0), (0, -1, 0), (0, 0, -1),
        ] {
            #expect(throws: WebAssemblyTrap.memoryOutOfBounds) {
                try run(
                    vm,
                    .memoryCopy(destination: 0, source: 0),
                    [.i32(destination), .i32(source), .i32(count)]
                )
            }
        }
        #expect(try memory.read(at: 65534, count: 2) == [1, 1])
        #expect(try memory.read(at: 0, count: 2) == [0, 0])
        #expect(throws: WebAssemblyTrap.memoryOutOfBounds) { try memory.read(at: 1, count: .max) }
    }

    @Test("growth respects declared and aggregate limits and initializes newly allocated entries")
    func growth() throws {
        let limits = WebAssemblyExecutionLimits(maximumMemoryPages: 2, maximumTableElements: 4)
        let vm = try makeStorage(table: [2, 0x6f, 1, 1, 2, 0x6f, 0, 2], memory: [1, 0, 1], limits: limits)
        #expect(try run(vm, .memoryGrow(0), [.i32(1)]) == [.i32(1)])
        #expect(try run(vm, .memoryGrow(0), [.i32(0)]) == [.i32(2)])
        #expect(try run(vm, .memoryGrow(0), [.i32(-1)]) == [.i32(-1)])
        #expect(try run(vm, .memoryGrow(0), [.i32(1)]) == [.i32(-1)])
        #expect(try run(vm, .memorySize(0)) == [.i32(2)])
        #expect(try exportedMemory(vm).read(at: 65536, count: 2) == [0, 0])
        let reference = WebAssemblyValue.external(.init())
        #expect(try run(vm, .tableGrow(0), [reference, .i32(1)]) == [.i32(1)])
        #expect(try run(vm, .tableGet(0), [.i32(1)]) == [reference])
        #expect(try run(vm, .tableGrow(1), [reference, .i32(1)]) == [.i32(-1)])
        #expect(try run(vm, .tableSize(1)) == [.i32(2)])
        #expect(throws: WebAssemblyLinkError.resourceLimit) {
            try makeStorage(table: [2, 0x70, 0, 2, 0x70, 0, 3], limits: limits)
        }
        #expect(throws: WebAssemblyLinkError.resourceLimit) {
            try makeStorage(memory: [1, 0, 3], limits: limits)
        }
    }

    @Test("interrupted growth preserves size and bulk instructions poll between chunks")
    func cancellation() throws {
        let vm = try makeStorage(table: [1, 0x70, 0, 0], memory: [1, 0, 1])
        func interrupted(_ instruction: WebAssemblyInstruction, _ operands: [WebAssemblyValue]) throws {
            var stack = operands
            var polls = 0
            let budget = WebAssemblyExecutionBudget(fuel: nil) {
                polls += 1
                return polls > 2
            }
            try vm.execute(instruction, stack: &stack, budget: budget)
        }
        #expect(throws: WebAssemblyTrap.cancelled) { try interrupted(.memoryGrow(0), [.i32(4096)]) }
        #expect(try run(vm, .memorySize(0)) == [.i32(1)])
        #expect(throws: WebAssemblyTrap.cancelled) {
            try interrupted(.tableGrow(0), [.function(nil), .i32(4096)])
        }
        #expect(try run(vm, .tableSize(0)) == [.i32(0)])
        #expect(throws: WebAssemblyTrap.cancelled) {
            try interrupted(.memoryFill(0), [.i32(0), .i32(5), .i32(65536)])
        }
        var stack: [WebAssemblyValue] = [.i32(0), .i32(8), .i32(65536)]
        let budget = WebAssemblyExecutionBudget(fuel: 1) { false }
        #expect(throws: WebAssemblyTrap.fuelExhausted) {
            try vm.execute(.memoryFill(0), stack: &stack, budget: budget)
        }
        #expect(try exportedMemory(vm).read(at: 65535, count: 1) == [0])
    }

    @Test("large table growth initializes only new slots and subsequent writes stay independent")
    func largeTable() throws {
        let table = try WebAssemblyTableInstance(element: .external, minimum: 1)
        let reference = WebAssemblyValue.external(.init())
        let size = 1 << 20
        #expect(try table.grow(size, value: reference) == 1)
        #expect(try table.get(0) == .external(nil))
        #expect(try table.get(1) == reference)
        #expect(try table.get(size) == reference)
        try table.set(size / 2, to: .external(nil))
        #expect(try table.get(size / 2) == .external(nil))
        #expect(try table.get(size / 4) == reference)
        #expect(try table.grow(2, value: .external(nil)) == Int32(size + 1))
        #expect(try table.get(size) == reference)
        #expect(try table.get(size + 1) == .external(nil))
    }

    @Test("table copy preserves reference identity and segment drops check even empty transfers")
    func tableSegments() throws {
        let vm = try makeStorage(
            table: [2, 0x6f, 0, 4, 0x6f, 0, 2],
            elements: [2, 5, 0x6f, 1, 0xd0, 0x6f, 0x0b, 7, 0x6f, 1, 0xd0, 0x6f, 0x0b]
        )
        let a = WebAssemblyValue.external(.init())
        let b = WebAssemblyValue.external(.init())
        try run(vm, .tableFill(0), [.i32(0), a, .i32(4)])
        try run(vm, .tableSet(0), [.i32(1), b])
        try run(vm, .tableCopy(destination: 0, source: 0), [.i32(1), .i32(0), .i32(3)])
        try run(vm, .tableCopy(destination: 1, source: 0), [.i32(0), .i32(1), .i32(2)])
        #expect(try run(vm, .tableGet(1), [.i32(0)]) == [a])
        #expect(try run(vm, .tableGet(1), [.i32(1)]) == [b])
        try run(vm, .tableInit(element: 0, table: 1), [.i32(1), .i32(0), .i32(1)])
        #expect(try run(vm, .tableGet(1), [.i32(1)]) == [.external(nil)])
        try run(vm, .elementDrop(0))
        for index: UInt32 in [0, 1] {
            let initialize = WebAssemblyInstruction.tableInit(element: index, table: 1)
            try run(vm, initialize, [.i32(2), .i32(0), .i32(0)])
            #expect(throws: WebAssemblyTrap.tableOutOfBounds) {
                try run(vm, initialize, [.i32(2), .i32(1), .i32(0)])
            }
        }
    }

    @Test("indirect calls distinguish bounds, nulls and incompatible signatures")
    func indirectCalls() throws {
        let vm = try makeStorage(table: [1, 0x70, 0, 2])
        let type = WebAssemblyFunctionType(parameters: [], results: [.i32])
        let function = WebAssemblyFunction(type: type) { _ in [.i32(7)] }
        try run(vm, .tableSet(0), [.i32(1), .function(function)])
        #expect(try vm.indirectFunction(table: 0, index: 1, type: type).call() == [.i32(7)])
        #expect(throws: WebAssemblyTrap.indirectCallTypeMismatch) {
            try vm.indirectFunction(table: 0, index: 1, type: .init(parameters: [], results: []))
        }
        #expect(throws: WebAssemblyTrap.uninitializedElement) {
            try vm.indirectFunction(table: 0, index: 0, type: type)
        }
        #expect(throws: WebAssemblyTrap.tableOutOfBounds) {
            try vm.indirectFunction(table: 0, index: -1, type: type)
        }
    }

    @Test("imports check current size and declared maximum and preserve shared storage")
    func sharedImports() throws {
        let memory = try WebAssemblyMemoryInstance(minimum: 1, maximum: 2)
        let table = try WebAssemblyTableInstance(element: .external, minimum: 2)
        let reference = WebAssemblyValue.external(.init())
        try table.set(0, to: reference)
        let imports: [UInt8] = [
            2, 0, 1, 109, 2, 1, 1, 2,  // memory m, one to two pages
            0, 1, 116, 1, 0x6f, 0, 2,  // table t, two or more entries
        ]
        let values: [String: WebAssemblyExternal] = ["m": .memory(memory), "t": .table(table)]
        let first = try makeStorage(
            imports: imports,
            values: values,
            elements: [1, 6, 0, 0x41, 0, 0x0b, 0x6f, 1, 0xd0, 0x6f, 0x0b]
        )
        #expect(try table.get(0) == .external(nil))
        try run(first, .tableSet(0), [.i32(1), reference])
        #expect(try run(first, .memoryGrow(0), [.i32(1)]) == [.i32(1)])
        #expect(try run(first, .memoryGrow(0), [.i32(1)]) == [.i32(-1)])
        let second = try makeStorage(
            imports: [1, 0, 1, 109, 2, 1, 2, 2],
            values: values,
            data: [1, 0, 0x41, 1, 0x0b, 1, 42]
        )
        #expect(try exportedMemory(second) === memory)
        #expect(try exportedMemory(first).read(at: 1, count: 1) == [42])
        #expect(try table.get(1) == reference)
        let uncapped = try WebAssemblyMemoryInstance(minimum: 1)
        #expect(throws: WebAssemblyLinkError.incompatibleImport(module: "", name: "m")) {
            try makeStorage(imports: imports, values: ["m": .memory(uncapped)])
        }
        #expect(throws: WebAssemblyLinkError.incompatibleImport(module: "", name: "t")) {
            try makeStorage(imports: imports, values: ["m": .memory(memory), "t": .memory(memory)])
        }
    }

    private func makeStorage(
        imports: [UInt8] = [],
        values: [String: WebAssemblyExternal] = [:],
        table: [UInt8] = [],
        memory: [UInt8] = [],
        elements: [UInt8] = [],
        data: [UInt8] = [],
        limits: WebAssemblyExecutionLimits = .init()
    ) throws -> WebAssemblyStorage {
        var bytes: [UInt8] = [0, 97, 115, 109, 1, 0, 0, 0]
        for (id, body) in [(2, imports), (4, table), (5, memory), (9, elements), (11, data)]
        where !body.isEmpty {
            bytes += [UInt8(id), UInt8(body.count)] + body
        }
        let module = try WebAssemblyModule(bytes: bytes).validate()
        let vm = WebAssemblyStorage()
        for item in module.declarations.imports {
            let value = try #require(values[item.name])
            try vm.link(item, value: value, limits: limits)
        }
        let budget = WebAssemblyExecutionBudget(fuel: limits.fuel) { false }
        try vm.initialize(module: module, limits: limits, budget: budget) {
            switch $0 {
            case .i32(let value): return .i32(value)
            case .refNull(.external): return .external(nil)
            default: throw WebAssemblyTrap.typeMismatch
            }
        }
        return vm
    }

    private func exportedMemory(_ vm: WebAssemblyStorage) throws -> WebAssemblyMemoryInstance {
        guard case .memory(let memory) = vm.export(.memory(index: 0)) else {
            throw WebAssemblyTrap.typeMismatch
        }
        return memory
    }

    @discardableResult
    private func run(
        _ vm: WebAssemblyStorage,
        _ instruction: WebAssemblyInstruction,
        _ operands: [WebAssemblyValue] = []
    ) throws -> [WebAssemblyValue] {
        var stack = operands
        let budget = WebAssemblyExecutionBudget(fuel: 1000) { false }
        try vm.execute(instruction, stack: &stack, budget: budget)
        return stack
    }
}
