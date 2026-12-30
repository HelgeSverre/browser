import Testing

@testable import WebAssembly

struct WebAssemblyCustomPageSizesTests {
    @Test("The primary memory uses its declared page unit for size, growth and access")
    func bytePages() throws {
        // f(delta) returns the old and new sizes, in pages.
        let body: [UInt8] = [0, 0x20, 0, 0x40, 0, 0x3f, 0, 11]
        let module = try wasmTestModule([
            (1, [1, 96, 1, 127, 2, 127, 127]), (3, [1, 0]),
            (5, [1, 9, 3, 6, 0x80, 0]), (7, [2, 1, 102, 0, 0, 1, 109, 2, 0]),
            (10, wasmCode([body])),
        ])
        let vm = try WebAssemblyInstance(module: module)
        guard case .memory(let memory) = vm.export("m") else {
            Issue.record("Missing memory")
            return
        }
        try memory.write([17], at: 2)
        #expect(throws: WebAssemblyTrap.memoryOutOfBounds) { try memory.read(at: 3, count: 1) }
        #expect(try vm.call("f", arguments: [.i32(2)]) == [.i32(3), .i32(5)])
        #expect(try memory.read(at: 2, count: 3) == [17, 0, 0])
        #expect(try vm.call("f", arguments: [.i32(2)]) == [.i32(-1), .i32(5)])
    }

    @Test("Different page sizes share a byte budget")
    func mixedUnits() throws {
        let body: [UInt8] = [0, 0x20, 0, 0x40, 1, 0x3f, 1, 11]
        let module = try wasmTestModule([
            (1, [1, 96, 1, 127, 2, 127, 127]), (3, [1, 0]),
            (5, [2, 0, 1, 8] + unsignedLEB(65_535) + [0]),
            (7, [1, 1, 102, 0, 0]), (10, wasmCode([body])),
        ])
        #expect(throws: WebAssemblyLinkError.resourceLimit) {
            try WebAssemblyInstance(module: module, limits: .init(maximumMemoryPages: 1))
        }
        var exact = WebAssemblyExecutionLimits()
        exact.maximumMemoryBytes = 131_071
        let full = try WebAssemblyInstance(module: module, limits: exact)
        #expect(try full.call("f", arguments: [.i32(1)]) == [.i32(-1), .i32(65_535)])
        let vm = try WebAssemblyInstance(module: module, limits: .init(maximumMemoryPages: 2))
        #expect(try vm.call("f", arguments: [.i32(1)]) == [.i32(65_535), .i32(65_536)])
        #expect(try vm.call("f", arguments: [.i32(1)]) == [.i32(-1), .i32(65_536)])
    }

    @Test("A memory import matches the page unit even at zero length", arguments: [UInt8(0), 16])
    func matchingUnits(exponent: UInt8) throws {
        let module = try wasmTestModule([(2, [1, 1, 101, 1, 109, 2, 8, 0, exponent])])
        let same = try WebAssemblyMemoryInstance(minimum: 0, pageSize: 1 << exponent)
        _ = try WebAssemblyInstance(module: module, imports: { _ in .memory(same) })
        let other = try WebAssemblyMemoryInstance(minimum: 0, pageSize: exponent == 0 ? 65_536 : 1)
        #expect(throws: WebAssemblyLinkError.incompatibleImport(module: "e", name: "m")) {
            try WebAssemblyInstance(module: module, imports: { _ in .memory(other) })
        }
    }

    @Test("The page count and the byte size must both fit the address type")
    func limits() throws {
        for exponent: UInt8 in [1, 15, 17, 65] {
            #expect(throws: WebAssemblyBinaryError.self) {
                try wasmTestModule([(5, [1, 8, 0, exponent])])
            }
        }
        for (exponent, cap) in [(UInt8(0), UInt64(UInt32.max)), (16, 65_536)] {
            _ = try wasmTestModule([(5, [1, 9, 0] + unsignedLEB(cap) + [exponent])])
            #expect(throws: WebAssemblyBinaryError.memoryLimitExceedsMaximum(cap + 1)) {
                try wasmTestModule([(5, [1, 9, 0] + unsignedLEB(cap + 1) + [exponent])])
            }
        }
        let wide = try wasmTestModule([(5, [1, 13, 1] + unsignedLEB(.max) + [0])])
        _ = try WebAssemblyInstance(module: wide)
    }
}
