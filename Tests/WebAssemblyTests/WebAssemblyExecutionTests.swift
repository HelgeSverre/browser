import Testing

@testable import WebAssembly

@Suite("WebAssembly execution")
struct WebAssemblyExecutionTests {
    @Test("an exported imported function checks typed references in its defining module")
    func importedTypedFunctionUsesDefiningTypes() throws {
        // The structurally equivalent structs intentionally occupy different
        // type indices. The function is defined in `provider` and re-exported
        // by `consumer`.
        let provider = try wasmTestModule([
            (
                1,
                [
                    4,
                    0x60, 0, 0,
                    0x5f, 0,
                    0x60, 1, 0x63, 1, 1, 0x7f,
                    0x60, 0, 1, 0x63, 1,
                ]
            ),
            (3, [2, 2, 3]),
            (7, [2, 1, 102, 0, 0, 4, 109, 97, 107, 101, 0, 1]),
            (10, wasmCode([[0, 0x20, 0, 0x1a, 0x41, 42, 0x0b], [0, 0xfb, 0, 1, 0x0b]])),
        ])
        let providerInstance = try WebAssemblyInstance(module: provider)
        guard case .function(let function) = providerInstance.export("f"),
            case .gc(let value?) = try providerInstance.call("make").first
        else {
            Issue.record("Missing provider exports")
            return
        }

        let consumer = try wasmTestModule([
            (1, [2, 0x5f, 0, 0x60, 1, 0x63, 0, 1, 0x7f]),
            (2, [1, 1, 109, 1, 102, 0, 1]),
            (7, [1, 1, 102, 0, 0]),
        ])
        let consumerInstance = try WebAssemblyInstance(
            module: consumer,
            imports: { _ in .function(function) }
        )
        #expect(try consumerInstance.call("f", arguments: [.gc(value)]) == [.i32(42)])
    }

    @Test("packed array loads extend after truncation and check the unsigned index")
    func packedArrays() throws {
        // array.new with the low byte of the first parameter, array.get_s or array.get_u
        for op: UInt8 in [12, 13] {
            let module = try wasmTestModule([
                (1, [2, 0x5e, 0x78, 1, 0x60, 2, 127, 127, 1, 127]), (3, [1, 1]), (7, [1, 1, 102, 0, 0]),
                (10, wasmCode([[0, 32, 0, 65, 2, 251, 6, 0, 32, 1, 251, op, 0, 11]])),
            ])
            let instance = try WebAssemblyInstance(module: module)
            #expect(try instance.call("f", arguments: [.i32(511), .i32(1)]) == [.i32(op == 12 ? -1 : 255)])
            #expect(throws: WebAssemblyTrap.arrayOutOfBounds) {
                try instance.call("f", arguments: [.i32(1), .i32(-1)])
            }
        }
    }

    @Test("typed calls use the referenced function and trap on a null target")
    func typedCalls() throws {
        let binary = try wasmTestModule([
            (1, [2, 96, 0, 1, 127, 96, 1, 99, 0, 1, 127]), (3, [2, 0, 1]),
            (7, [2, 1, 97, 0, 0, 1, 102, 0, 1]), (10, wasmCode([[0, 65, 15, 11], [0, 32, 0, 20, 0, 11]])),
        ])
        let instance = try WebAssemblyInstance(module: binary)
        guard case .function(let fn) = instance.export("a") else {
            Issue.record("Missing export")
            return
        }
        #expect(try instance.call("f", arguments: [.function(fn)]) == [.i32(15)])
        #expect(throws: WebAssemblyTrap.nullReference) { try instance.call("f", arguments: [.function(nil)]) }
    }

    @Test("recursive structs keep reachable cycles and release their external fields when unrooted")
    func recursiveStructs() throws {
        // Two mutable links and one external payload shared through a recursive type.
        let binary = try wasmTestModule([
            (1, [2, 78, 1, 95, 2, 99, 0, 1, 111, 0, 96, 1, 111, 1, 100, 0]), (3, [1, 1]),
            (7, [1, 1, 102, 0, 0]),
            (
                10,
                wasmCode([
                    [
                        1, 1, 99, 0, 208, 0, 32, 0, 251, 0, 0, 34, 1, 32, 1, 208, 111, 251, 0, 0, 251, 5, 0,
                        0, 32, 1, 212, 11,
                    ]
                ])
            ),
        ])
        weak var witness: WebAssemblyExternalReference?
        func exercise() throws {
            let vm = try WebAssemblyInstance(module: binary)
            let value = WebAssemblyExternalReference()
            witness = value
            guard case .gc(let a?) = try vm.call("f", arguments: [.external(value)]).first,
                case .gc(let b?) = a[0]
            else {
                Issue.record("Missing links")
                return
            }
            #expect(b[0] == .gc(a))
            #expect(a[1] == .external(value))
        }
        try exercise()
        #expect(witness == nil)
    }

    @Test("wide signed and unsigned products return the low half first")
    func wideProducts() throws {
        for opcode: UInt8 in [21, 22] {
            let module = try function(
                signature: [96, 0, 2, 126, 126],
                body: [0, 66, 127, 66, 3, 252, opcode, 11]
            )
            let result = try WebAssemblyInstance(module: module).call("f")
            #expect(result == [.i64(-3), .i64(opcode == 21 ? -1 : 2)])
        }
    }

    @Test("initializers can multiply an earlier immutable global")
    func extendedInitializer() throws {
        let module = try wasmTestModule([
            (6, [2, 127, 0, 65, 7, 11, 127, 0, 35, 0, 65, 3, 108, 11]), (7, [1, 1, 103, 3, 1]),
        ])
        let instance = try WebAssemblyInstance(module: module)
        guard case .global(let global) = instance.export("g") else {
            Issue.record("Missing global")
            return
        }
        #expect(global.value == .i32(21))
    }

    @Test("distinct exception tags keep identity when imported and re-exported")
    func tagIdentity() throws {
        let module = try wasmTestModule([
            (1, [1, 96, 1, 127, 0]), (2, [1, 1, 109, 1, 116, 4, 0, 0]), (13, [1, 0, 0]),
            (7, [2, 1, 97, 4, 0, 1, 98, 4, 1]),
        ])
        let tag = WebAssemblyTag(parameters: [.i32])
        let instance = try WebAssemblyInstance(module: module, imports: { _ in .tag(tag) })
        guard case .tag(let a) = instance.export("a"), case .tag(let b) = instance.export("b") else {
            Issue.record("Missing tag")
            return
        }
        #expect(a === tag && b !== tag)
        #expect(throws: WebAssemblyLinkError.incompatibleImport(module: "m", name: "t")) {
            try WebAssemblyInstance(module: module, imports: { _ in .tag(WebAssemblyTag(parameters: [])) })
        }
    }

    @Test("Tag imports preserve the member of a recursive group across re-exports")
    func tagTypeIdentity() throws {
        // Two members with identical parameters still define distinct tag types.
        let signature: [UInt8] = [0x60, 1, 0x7e, 0]
        let group: [UInt8] = [0x4e, 2] + signature + signature
        let producer = try WebAssemblyInstance(
            module: wasmTestModule([
                (1, [1] + group), (13, [1, 0, 1]), (7, [1, 1, 116, 4, 0]),
            ])
        )
        guard case .tag(let exported) = producer.export("t") else {
            Issue.record("Missing tag")
            return
        }
        func link(_ tag: WebAssemblyTag, index: UInt8) throws -> WebAssemblyInstance {
            // An unrelated leading type shifts the group to indices 1 and 2.
            let module = try wasmTestModule([
                (1, [2] + signature + group), (2, [1, 1, 109, 1, 116, 4, 0, index]),
                (7, [1, 1, 116, 4, 0]),
            ])
            return try WebAssemblyInstance(module: module, imports: { _ in .tag(tag) })
        }
        guard case .tag(let forwarded) = try link(exported, index: 2).export("t") else {
            Issue.record("Missing re-export")
            return
        }
        #expect(forwarded === exported)
        let incompatible = WebAssemblyLinkError.incompatibleImport(module: "m", name: "t")
        #expect(throws: incompatible) { try link(forwarded, index: 1) }
        #expect(throws: incompatible) { try link(forwarded, index: 0) }
        #expect(throws: incompatible) { try link(WebAssemblyTag(parameters: [.i64]), index: 2) }
    }

    @Test("byte lane addition wraps without carrying into the next lane")
    func vectorAddition() throws {
        let module = try wasmTestModule([
            (1, [1, 0x60, 1, 0x7f, 1, 0x7f]), (3, [1, 0]), (7, [1, 1, 102, 0, 0]),
            (10, wasmCode([[0, 0x20, 0, 0xfd, 15, 0x41, 1, 0xfd, 15, 0xfd, 110, 0xfd, 22, 15, 0x0b]])),
        ])
        let instance = try WebAssemblyInstance(module: module)
        #expect(try instance.call("f", arguments: [.i32(255)]) == [.i32(0)])
        #expect(try instance.call("f", arguments: [.i32(127)]) == [.i32(128)])
    }

    @Test("a shuffle reads both operands in lane order and preserves surrounding scalars")
    func mixedVectorOperands() throws {
        let module = try function(
            signature: [0x60, 0, 1, 0x7f],
            body: [
                0, 0x41, 3,  // keep an i32 under the vectors
                0xfd, 12, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
                0x41, 19, 0xfd, 15,  // i8x16.splat 19
                0xfd, 13, 31, 1, 16, 7, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
                0x41, 1, 0xfd, 0x6b,  // i8x16.shl 1
                0xfd, 27, 0, 0x6a, 0x0b,  // i32x4.extract_lane 0, add
            ]
        )
        #expect(try WebAssemblyInstance(module: module).call("f") == [.i32(0x0e26_0226 + 3)])
        #expect(throws: WebAssemblyTrap.fuelExhausted) {
            try WebAssemblyInstance(module: module, limits: .init(fuel: 4)).call("f")
        }
        #expect(throws: WebAssemblyTrap.stackOverflow) {
            try WebAssemblyInstance(module: module, limits: .init(maximumStackValues: 1)).call("f")
        }
    }

    @Test("a typed host function checks arguments before entry and results before return")
    func hostTypes() throws {
        var called = false
        let type = WebAssemblyFunctionType(parameters: [.i64], results: [.i32])
        let function = WebAssemblyFunction(type: type) { values in
            called = true
            return values
        }
        #expect(throws: WebAssemblyTrap.typeMismatch) { try function.call([.i32(4)]) }
        #expect(!called)
        #expect(throws: WebAssemblyTrap.typeMismatch) { try function.call([.i64(4)]) }
        #expect(called)
    }

    @Test("start initializes mutable state once and nested calls retain the caller's operands")
    func instantiate() throws {
        let binary = try wasmTestModule([
            (1, [2, 0x60, 1, 0x7f, 1, 0x7f, 0x60, 0, 0]),
            (2, [1, 1, 101, 1, 104, 0, 0]),  // e.h
            (3, [3, 0, 0, 1]),
            (6, [1, 0x7f, 1, 0x41, 1, 0x0b]),
            (7, [2, 1, 102, 0, 1, 1, 103, 3, 0]),  // function f, global g
            (8, [3]),
            (
                10,
                wasmCode([
                    [0, 0x20, 0, 0x23, 0, 0x10, 2, 0x24, 0, 0x10, 2, 0x0b],
                    [0, 0x20, 0, 0x10, 0, 0x0f, 0, 0x0b],
                    [0, 0x23, 0, 0x10, 0, 0x24, 0, 0x0b],
                ])
            ),
        ])
        let type = WebAssemblyFunctionType(parameters: [.i32], results: [.i32])
        let double = WebAssemblyFunction(type: type) { arguments in
            guard case .i32(let value) = arguments.first else { throw WebAssemblyTrap.typeMismatch }
            return [.i32(value &* 2)]
        }
        func instantiate() throws -> WebAssemblyInstance {
            try WebAssemblyInstance(
                module: binary,
                imports: { item in
                    item.module == "e" && item.name == "h" ? .function(double) : nil
                }
            )
        }
        let first = try instantiate()
        guard case .global(let state) = first.export("g") else {
            Issue.record("Missing exported global")
            return
        }
        #expect(state.value == .i32(2))
        #expect(try first.call("f", arguments: [.i32(7)]) == [.i32(14)])
        #expect(try first.call("f", arguments: [.i32(-5)]) == [.i32(-10)])
        #expect(state.value == .i32(8))
        guard case .global(let other) = try instantiate().export("g") else {
            Issue.record("Missing second exported global")
            return
        }
        #expect(other.value == .i32(2))

        #expect(throws: WebAssemblyLinkError.missingImport(module: "e", name: "h")) {
            try WebAssemblyInstance(module: binary)
        }
        let invalid = WebAssemblyFunction(type: .init(parameters: [], results: [])) { _ in [] }
        #expect(throws: WebAssemblyLinkError.incompatibleImport(module: "e", name: "h")) {
            try WebAssemblyInstance(module: binary, imports: { _ in .function(invalid) })
        }
        let trap = WebAssemblyFunction(type: type) { _ in throw WebAssemblyTrap.unreachable }
        #expect(throws: WebAssemblyTrap.unreachable) {
            try WebAssemblyInstance(module: binary, imports: { _ in .function(trap) })
        }
    }

    @Test("a branch table exits a block or the function with just the target results")
    func branches() throws {
        let binary = try function(
            signature: [0x60, 1, 0x7f, 2, 0x7f, 0x7e],
            body: [
                0, 0x41, 12, 0x02, 0, 0x42, 5, 0x20, 0, 0x0e, 1, 0, 1, 0x0b,
                0x1a, 0x42, 6, 0x0b,
            ]
        )
        let instance = try WebAssemblyInstance(module: binary)
        #expect(try instance.call("f", arguments: [.i32(0)]) == [.i32(12), .i64(6)])
        #expect(try instance.call("f", arguments: [.i32(-1)]) == [.i32(12), .i64(5)])
    }

    @Test("a result passes through deeply nested block labels")
    func nestedBlocks() throws {
        let depth = 1 << 14
        var body: [UInt8] = [0]
        for _ in 0..<depth { body += [0x02, 0x7f] }
        body += [0x41, 42]
        body += repeatElement(UInt8(0x0b), count: depth + 1)
        let nested = try function(signature: [0x60, 0, 1, 0x7f], body: body)
        #expect(try WebAssemblyInstance(module: nested).call("f") == [.i32(42)])
    }

    @Test("loop branches restart with their parameters and both if arms produce results")
    func loop() throws {
        let binary = try function(
            signature: [0x60, 1, 0x7f, 1, 0x7f],
            body: [
                1, 1, 0x7f, 0x20, 0, 0x03, 0, 0x21, 1, 0x41, 0, 0x20, 1, 0x0d, 0,
                0x1a, 0x20, 0, 0x04, 0x7f, 0x41, 5, 5, 0x41, 7, 0x0b, 0x0b, 0x0b,
            ]
        )
        let instance = try WebAssemblyInstance(module: binary)
        #expect(try instance.call("f", arguments: [.i32(3)]) == [.i32(5)])
        #expect(try instance.call("f", arguments: [.i32(0)]) == [.i32(7)])
    }

    @Test("the implicit else arm keeps block parameters and a taken unreachable traps")
    func implicitElse() throws {
        let binary = try function(
            signature: [0x60, 1, 0x7f, 1, 0x7f],
            body: [
                1, 1, 0x7f, 0x41, 5, 0x22, 1, 0x20, 0, 0x04, 0, 0, 0x0b,
                0x41, 6, 0x20, 1, 0x1b, 0x0b,
            ]
        )
        let instance = try WebAssemblyInstance(module: binary)
        #expect(throws: WebAssemblyTrap.unreachable) { try instance.call("f", arguments: [.i32(-1)]) }
        #expect(try instance.call("f", arguments: [.i32(0)]) == [.i32(5)])
    }

    @Test("guest recursion can unwind a deep stack of calls")
    func recursiveCountdown() throws {
        // Return 42 at zero, otherwise call f(n - 1).
        func countdown(_ opcode: UInt8) throws -> WebAssemblyValidatedModule {
            try function(
                signature: [0x60, 1, 0x7f, 1, 0x7f],
                body: [
                    0, 0x20, 0, 0x04, 0x7f, 0x20, 0, 0x41, 1, 0x6b, opcode, 0,
                    0x05, 0x41, 42, 0x0b, 0x0b,
                ]
            )
        }
        let binary = try countdown(0x10)
        let instance = try WebAssemblyInstance(module: binary)
        #expect(try instance.call("f", arguments: [.i32(2048)]) == [.i32(42)])
        let limited = try WebAssemblyInstance(module: binary, limits: .init(maximumCallDepth: 8))
        #expect(throws: WebAssemblyTrap.callDepthExceeded) { try limited.call("f", arguments: [.i32(8)]) }
        let tail = try WebAssemblyInstance(
            module: countdown(0x12),
            limits: .init(maximumCallDepth: 1, maximumStackValues: 4)
        )
        #expect(try tail.call("f", arguments: [.i32(64)]) == [.i32(42)])
    }

    @Test("operand growth and endless loops exhaust independent budgets")
    func executionLimits() throws {
        // The last local receives 42 and the first still has its zero initializer.
        let locals = try function(
            signature: [0x60, 0, 1, 0x7f],
            body: [
                1, 0x81, 0x80, 0x40, 0x7f,
                0x41, 42, 0x21, 0x80, 0x80, 0x40,
                0x20, 0, 0x20, 0x80, 0x80, 0x40, 0x6a, 0x0b,
            ]
        )
        #expect(try WebAssemblyInstance(module: locals).call("f") == [.i32(42)])
        let limited = try WebAssemblyInstance(module: locals, limits: .init(maximumStackValues: 9))
        #expect(throws: WebAssemblyTrap.stackOverflow) { try limited.call("f") }
        let infinite = try function(body: [0, 0x03, 0x40, 0x0c, 0, 0x0b, 0x0b])
        let short = try WebAssemblyInstance(module: infinite, limits: .init(fuel: 8))
        #expect(throws: WebAssemblyTrap.fuelExhausted) { try short.call("f") }
        var polls = 0
        let cancellable = try WebAssemblyInstance(
            module: infinite,
            isCancelled: {
                polls += 1
                return polls > 12
            }
        )
        #expect(throws: WebAssemblyTrap.cancelled) { try cancellable.call("f") }
    }

    @Test("a global keeps an exported function callable until its last owner releases it")
    func referenceLifetime() throws {
        let binary = try wasmTestModule([
            (1, [1, 0x60, 0, 1, 0x7f]),
            (3, [1, 0]),
            (6, [1, 0x70, 1, 0xd2, 0, 0x0b]),
            (7, [1, 1, 103, 3, 0]),
            (10, wasmCode([[0, 0x23, 0, 0xd1, 0x0b]])),
        ])
        weak var observed: WebAssemblyInstance?
        func getGlobal() throws -> WebAssemblyGlobalInstance {
            let instance = try WebAssemblyInstance(module: binary)
            observed = instance
            guard case .global(let global) = instance.export("g") else {
                throw WebAssemblyTrap.typeMismatch
            }
            return global
        }
        func checkReference() throws {
            let global = try getGlobal()
            guard case .function(let function?) = global.value else {
                Issue.record("Missing function in exported global")
                return
            }
            #expect(try function.call() == [.i32(0)])
            try global.set(.function(nil))
            #expect(try function.call() == [.i32(1)])
            try global.set(.function(function))
        }
        try checkReference()
        #expect(observed == nil)
    }

    @Test("guest imports switch to the callee's globals while sharing the caller's call limit")
    func guestImports() throws {
        let reader = try wasmTestModule([
            (1, [1, 0x60, 0, 1, 0x7f]),
            (2, [1, 1, 101, 1, 103, 3, 0x7f, 1]),
            (3, [1, 0]),
            (7, [1, 1, 102, 0, 0]),
            (10, wasmCode([[0, 0x23, 0, 0x0b]])),
        ])
        let shared = WebAssemblyGlobalInstance(.i32(9), mutable: true)
        let provider = try WebAssemblyInstance(module: reader, imports: { _ in .global(shared) })
        let caller = try wasmTestModule([
            (1, [1, 0x60, 0, 1, 0x7f]),
            (2, [1, 1, 101, 1, 102, 0, 0]),
            (3, [1, 0]),
            (7, [1, 1, 102, 0, 1]),
            (10, wasmCode([[0, 0x10, 0, 0x0b]])),
        ])
        func consumer(depth: Int) throws -> WebAssemblyInstance {
            try WebAssemblyInstance(
                module: caller,
                limits: .init(maximumCallDepth: depth),
                imports: { provider.export($0.name) }
            )
        }
        let instance = try consumer(depth: 2)
        #expect(try instance.call("f") == [.i32(9)])
        try shared.set(.i32(-2))
        #expect(try instance.call("f") == [.i32(-2)])
        #expect(throws: WebAssemblyTrap.callDepthExceeded) { try consumer(depth: 1).call("f") }
        #expect(throws: WebAssemblyLinkError.incompatibleImport(module: "e", name: "g")) {
            try WebAssemblyInstance(module: reader, imports: { _ in .global(.init(.i32(0))) })
        }
    }

    @Test("indirect calls consume live imported memory initialized by an active segment")
    func indirectCallFromMemory() throws {
        let binary = try wasmTestModule([
            (1, [1, 0x60, 1, 0x7f, 1, 0x7f]),
            (2, [1, 1, 101, 1, 109, 2, 0, 1]),
            (3, [2, 0, 0]),
            (4, [1, 0x70, 0, 1]),
            (7, [2, 1, 102, 0, 1, 1, 109, 2, 0]),
            (9, [1, 0, 0x41, 0, 0x0b, 1, 0]),
            (
                10,
                wasmCode([
                    [0, 0x20, 0, 0x41, 2, 0x6c, 0x0b],
                    [0, 0x20, 0, 0x28, 2, 0, 0x41, 0, 0x11, 0, 0, 0x0b],
                ])
            ),
            (11, [1, 0, 0x41, 4, 0x0b, 1, 21]),
        ])
        let memory = try WebAssemblyMemoryInstance(minimum: 1)
        let instance = try WebAssemblyInstance(module: binary, imports: { _ in .memory(memory) })
        guard case .memory(let exported) = instance.export("m") else {
            Issue.record("Missing memory export")
            return
        }
        #expect(exported === memory)
        #expect(try instance.call("f", arguments: [.i32(4)]) == [.i32(42)])
        try memory.write([9], at: 4)
        #expect(try instance.call("f", arguments: [.i32(4)]) == [.i32(18)])
        #expect(throws: WebAssemblyTrap.memoryOutOfBounds) {
            try instance.call("f", arguments: [.i32(-1)])
        }
    }

    @Test("Arithmetic on two locals preserves operand order, rounding and execution limits")
    func arithmeticOnLocals() throws {
        let subtract = try function(
            signature: [0x60, 2, 0x7f, 0x7f, 1, 0x7f],
            body: [0, 0x20, 0, 0x20, 1, 0x6b, 0x0b]
        )
        let args: [WebAssemblyValue] = [.i32(.min), .i32(1)]
        let enough = try WebAssemblyInstance(module: subtract, limits: .init(maximumStackValues: 4, fuel: 4))
        #expect(try enough.call("f", arguments: args) == [.i32(.max)])
        #expect(throws: WebAssemblyTrap.stackOverflow) {
            try WebAssemblyInstance(module: subtract, limits: .init(maximumStackValues: 3))
                .call("f", arguments: args)
        }
        #expect(throws: WebAssemblyTrap.fuelExhausted) {
            try WebAssemblyInstance(module: subtract, limits: .init(fuel: 3)).call("f", arguments: args)
        }

        // Round the product to f32 before subtracting 1. (1 + 2^-23) * (1 - 2^-23) rounds to 1.
        let product = try function(
            signature: [0x60, 2, 0x7d, 0x7d, 1, 0x7d],
            body: [0, 0x20, 0, 0x20, 1, 0x94, 0x43, 0, 0, 0x80, 0x3f, 0x93, 0x0b]
        )
        let instance = try WebAssemblyInstance(module: product)
        #expect(try instance.call("f", arguments: [.f32(0x3f80_0001), .f32(0x3f7f_fffe)]) == [.f32(0)])

        let mixed = try function(
            signature: [0x60, 3, 0x70, 0x7d, 0x7d, 2, 0x70, 0x7d],
            body: [0, 0x20, 0, 0x20, 1, 0x20, 2, 0x93, 0x0b]
        )
        let negativeZero = WebAssemblyValue.f32(0x8000_0000)
        let ref = WebAssemblyValue.function(nil)
        let values = try WebAssemblyInstance(module: mixed).call(
            "f",
            arguments: [ref, negativeZero, .f32(0)]
        )
        #expect(values == [ref, negativeZero])
    }

    @Test("Loads from a local address preserve bits, bounds and execution limits")
    func loadsFromLocalAddress() throws {
        for (opcode, result, expected) in [
            (UInt8(0x28), UInt8(0x7f), WebAssemblyValue.i32(.min)),
            (0x2a, 0x7d, .f32(0x8000_0000)),
        ] {
            // An offset of 3 gives both an unaligned read and the last full word in the page.
            let module = try wasmTestModule([
                (1, [1, 0x60, 1, 0x7f, 1, result]),
                (2, [1, 1, 101, 1, 109, 2, 0, 1]),
                (3, [1, 0]),
                (7, [1, 1, 102, 0, 0]),
                (10, wasmCode([[0, 0x20, 0, opcode, 2, 3, 0x0b]])),
            ])
            // Import the page so clearing it does not consume the instruction budget.
            let memory = try WebAssemblyMemoryInstance(minimum: 1)
            func makeInstance(stack: Int = 2, fuel: Int = 3) throws -> WebAssemblyInstance {
                try WebAssemblyInstance(
                    module: module,
                    limits: .init(maximumStackValues: stack, fuel: fuel),
                    imports: { _ in .memory(memory) }
                )
            }
            let instance = try makeInstance()
            for address: Int32 in [2, 65529] {
                try memory.write([0, 0, 0, 0x80], at: Int(address) + 3)
                #expect(try instance.call("f", arguments: [.i32(address)]) == [expected])
            }
            for address: Int32 in [65530, -1] {
                #expect(throws: WebAssemblyTrap.memoryOutOfBounds) {
                    try instance.call("f", arguments: [.i32(address)])
                }
            }
            let short = try makeInstance(fuel: 2)
            #expect(throws: WebAssemblyTrap.fuelExhausted) { try short.call("f", arguments: [.i32(0)]) }
            let shallow = try makeInstance(stack: 1)
            #expect(throws: WebAssemblyTrap.stackOverflow) { try shallow.call("f", arguments: [.i32(0)]) }
        }
    }

    @Test("batched fuel traps before side effects or later arithmetic traps")
    func batchedFuelExactness() throws {
        // global.set after scalar work must not mutate the global if fuel runs out first.
        let globalWrite = try wasmTestModule([
            (1, [1, 0x60, 0, 0]),
            (3, [1, 0]),
            (6, [1, 0x7f, 1, 0x41, 7, 0x0b]),
            (7, [2, 1, 102, 0, 0, 1, 103, 3, 0]),
            (10, wasmCode([[0, 0x41, 1, 0x41, 2, 0x6a, 0x24, 0, 0x0b]])),
        ])
        let shortGlobal = try WebAssemblyInstance(module: globalWrite, limits: .init(fuel: 3))
        #expect(throws: WebAssemblyTrap.fuelExhausted) { try shortGlobal.call("f") }
        guard case .global(let g) = shortGlobal.export("g") else {
            Issue.record("Missing global export")
            return
        }
        #expect(g.value == .i32(7))
        let enoughGlobal = try WebAssemblyInstance(module: globalWrite, limits: .init(fuel: 5))
        _ = try enoughGlobal.call("f")
        guard case .global(let g2) = enoughGlobal.export("g") else {
            Issue.record("Missing global export")
            return
        }
        #expect(g2.value == .i32(3))

        // i32.div_s by zero reports fuelExhausted if fuel runs out before the division,
        // and integerDivideByZero once fuel reaches the division.
        let divide = try function(
            signature: [0x60, 0, 1, 0x7f],
            body: [0, 0x41, 1, 0x41, 0, 0x6d, 0x0b]
        )
        #expect(throws: WebAssemblyTrap.fuelExhausted) {
            try WebAssemblyInstance(module: divide, limits: .init(fuel: 2)).call("f")
        }
        #expect(throws: WebAssemblyTrap.integerDivideByZero) {
            try WebAssemblyInstance(module: divide, limits: .init(fuel: 3)).call("f")
        }

        // Linear memory store must not mutate memory when fuel exhausts before the store.
        let storeMod = try wasmTestModule([
            (1, [1, 0x60, 0, 0]),
            (2, [1, 1, 101, 1, 109, 2, 0, 1]),
            (3, [1, 0]),
            (7, [2, 1, 102, 0, 0, 1, 109, 2, 0]),
            (10, wasmCode([[0, 0x41, 0, 0x41, 42, 0x36, 2, 0, 0x0b]])),
        ])
        let memory = try WebAssemblyMemoryInstance(minimum: 1)
        let shortMem = try WebAssemblyInstance(
            module: storeMod,
            limits: .init(fuel: 2),
            imports: { _ in .memory(memory) }
        )
        #expect(throws: WebAssemblyTrap.fuelExhausted) { try shortMem.call("f") }
        #expect(try memory.read(at: 0, count: 4) == [0, 0, 0, 0])
    }

    @Test("unboxed stack handles deep growth, mixed side-buffer values, and all scalar widths")
    func unboxedStackAndMemoryWidths() throws {
        // Recursive sum exceeding the initial 1024-slot stack capacity.
        let deepSum = try function(
            signature: [0x60, 1, 0x7f, 1, 0x7f],
            body: [
                0, 0x20, 0, 0x04, 0x7f,
                0x20, 0, 0x20, 0, 0x41, 1, 0x6b, 0x10, 0, 0x6a,
                0x05, 0x41, 0, 0x0b, 0x0b,
            ]
        )
        #expect(try WebAssemblyInstance(module: deepSum).call("f", arguments: [.i32(600)]) == [.i32(180300)])

        // Mix scalar ops with lazy side-buffer reference creation, select, drop, and round-trip.
        let mixed = try wasmTestModule([
            (1, [1, 0x60, 1, 0x7f, 1, 0x7f]),
            (3, [1, 0]),
            (7, [1, 1, 102, 0, 0]),
            (
                10,
                wasmCode([
                    [
                        1, 1, 0x70,
                        0xd0, 0x70, 0x22, 1,
                        0xd0, 0x70, 0x20, 0, 0x1c, 1, 0x70,
                        0xd1,
                        0x20, 1, 0x1a,
                        0x20, 0, 0x41, 10, 0x20, 0, 0x1b,
                        0x6a, 0x0b,
                    ]
                ])
            ),
        ])
        let mixedInst = try WebAssemblyInstance(module: mixed)
        #expect(try mixedInst.call("f", arguments: [.i32(1)]) == [.i32(2)])
        #expect(try mixedInst.call("f", arguments: [.i32(0)]) == [.i32(11)])

        // Sign- and zero-extending linear memory loads across widths with unaligned offset.
        let widths = try wasmTestModule([
            (1, [1, 0x60, 0, 1, 0x7f]),
            (3, [1, 0]),
            (5, [1, 0x00, 0x01]),
            (7, [1, 1, 102, 0, 0]),
            (
                10,
                wasmCode([
                    [
                        0,
                        0x41, 3, 0x41, 0x7f, 0x3a, 0, 0,
                        0x41, 3, 0x2c, 0, 0,
                        0x41, 3, 0x2d, 0, 0,
                        0x6a,
                        0x41, 5, 0x42, 0x7f, 0x3d, 1, 0,
                        0x41, 5, 0x32, 1, 0, 0xa7,
                        0x6a,
                        0x41, 10, 0x42, 0x7f, 0x3e, 2, 0,
                        0x41, 10, 0x34, 2, 0, 0xa7,
                        0x6a, 0x0b,
                    ]
                ])
            ),
        ])
        #expect(try WebAssemblyInstance(module: widths).call("f") == [.i32(252)])
    }

    @Test("cross-instance tail calls, deep indirect calls, and tail host calls preserve state")
    func crossInstanceTailAndHostCalls() throws {
        // 1. A.f1 calls A.f2, which tail-calls B.g; returning to A.f1 must still read A's global.
        let moduleB = try wasmTestModule([
            (1, [1, 0x60, 0, 1, 0x7f]),
            (3, [1, 0]),
            (6, [1, 0x7f, 0, 0x41, 0xe3, 0x00, 0x0b]),  // B global 0 = 99
            (7, [1, 1, 103, 0, 0]),
            (10, wasmCode([[0, 0x23, 0, 0x0b]])),
        ])
        let instanceB = try WebAssemblyInstance(module: moduleB)
        guard case .function(let fnB) = instanceB.export("g") else {
            Issue.record("Missing B.g export")
            return
        }
        let moduleA = try wasmTestModule([
            (1, [1, 0x60, 0, 1, 0x7f]),
            (2, [1, 1, 101, 1, 103, 0, 0]),  // import e.g : () -> i32
            (3, [2, 0, 0]),  // func 1 = f2, func 2 = f1
            (6, [1, 0x7f, 0, 0x41, 10, 0x0b]),  // A global 0 = 10
            (7, [1, 2, 102, 49, 0, 2]),  // export "f1" = func 2
            (
                10,
                wasmCode([
                    [0, 0x12, 0, 0x0b],  // f2: return_call B.g
                    [0, 0x10, 1, 0x23, 0, 0x6a, 0x0b],  // f1: call f2 + A.global[0]
                ])
            ),
        ])
        let instanceA = try WebAssemblyInstance(module: moduleA, imports: { _ in .function(fnB) })
        #expect(try instanceA.call("f1") == [.i32(109)])

        // 2. Deep return_call target with >1024 locals/operands and >64 nested blocks grows raw stacks.
        var deepBody: [UInt8] = [1, 0x80, 0x10, 0x7f]  // 2048 i32 locals
        for _ in 0..<80 { deepBody += [0x02, 0x7f] }
        deepBody += [0x41, 7]
        deepBody += repeatElement(UInt8(0x0b), count: 81)
        let deepIndirect = try wasmTestModule([
            (1, [1, 0x60, 0, 1, 0x7f]),
            (3, [2, 0, 0]),
            (4, [1, 0x70, 0, 1]),
            (7, [1, 1, 102, 0, 0]),
            (9, [1, 0, 0x41, 0, 0x0b, 1, 1]),
            (10, wasmCode([[0, 0x41, 0, 0x13, 0, 0, 0x0b], deepBody])),
        ])
        #expect(try WebAssemblyInstance(module: deepIndirect).call("f") == [.i32(7)])

        // 3. Top-level return_call to a host function must run outside the memory borrow
        //    and preserve fuel charged by the host callback.
        let tailHostModule = try wasmTestModule([
            (1, [1, 0x60, 0, 1, 0x7f]),
            (2, [1, 1, 101, 1, 104, 0, 0]),
            (3, [1, 0]),
            (5, [1, 0x00, 0x01]),
            (7, [2, 1, 102, 0, 1, 1, 109, 2, 0]),
            (10, wasmCode([[0, 0x12, 0, 0x0b]])),
        ])
        var tailHostInst: WebAssemblyInstance?
        let hostGrow = WebAssemblyFunction(type: .init(parameters: [], results: [.i32])) { _ in
            guard case .memory(let mem) = tailHostInst?.export("m") else {
                throw WebAssemblyTrap.unreachable
            }
            let oldPages = try mem.grow(1)
            return [.i32(Int32(oldPages))]
        }
        tailHostInst = try WebAssemblyInstance(module: tailHostModule, imports: { _ in .function(hostGrow) })
        #expect(try tailHostInst!.call("f") == [.i32(1)])
        guard case .memory(let grown) = tailHostInst?.export("m") else {
            Issue.record("Missing grown memory export")
            return
        }
        #expect(grown.pages == 2)
    }

    @Test("fuel exhaustion drains remaining fuel so re-entrant callers cannot reuse it")
    func fuelExhaustionDrainsBudget() throws {
        let context = WebAssemblyExecutionContext(limits: .init(fuel: 4), isCancelled: { false })
        let innerMod = try function(
            signature: [0x60, 0, 1, 0x7f],
            body: [0, 0x41, 1, 0x41, 2, 0x6a, 0x41, 3, 0x6a, 0x0b]  // 6 instructions
        )
        let tinyMod = try function(signature: [0x60, 0, 1, 0x7f], body: [0, 0x41, 1, 0x0b])  // 2 instructions
        let inner = try WebAssemblyInstance(module: innerMod, execution: context, imports: { _ in nil })
        let tiny = try WebAssemblyInstance(module: tinyMod, execution: context, imports: { _ in nil })
        var firstError: Error?
        var secondError: Error?
        let host = WebAssemblyFunction(type: .init(parameters: [], results: [.i32])) { _ in
            do {
                _ = try inner.call("f")
            } catch {
                firstError = error
            }
            do {
                _ = try tiny.call("f")
            } catch {
                secondError = error
            }
            return [.i32(1)]
        }
        let outerMod = try wasmTestModule([
            (1, [1, 0x60, 0, 1, 0x7f]),
            (2, [1, 1, 101, 1, 104, 0, 0]),
            (3, [1, 0]),
            (7, [1, 1, 102, 0, 1]),
            (10, wasmCode([[0, 0x10, 0, 0x0b]])),
        ])
        let outer = try WebAssemblyInstance(
            module: outerMod,
            execution: context,
            imports: { _ in .function(host) }
        )
        #expect(throws: WebAssemblyTrap.fuelExhausted) { try outer.call("f") }
        #expect(firstError as? WebAssemblyTrap == .fuelExhausted)
        #expect(secondError as? WebAssemblyTrap == .fuelExhausted)
    }

    @Test(
        "try_table catches thrown payloads, rethrows via throw_ref, preserves tag identity, and traps uncaught"
    )
    func exceptionHandlingExecution() throws {
        // Types: 0: ()->i32, 1: (i32)->(), 2: ()->(), 3: (i32,i64)->()
        // Tags: 0: type 1 (i32), 1: type 1 (i32, distinct identity), 2: type 3 (i32,i64)
        let types: [UInt8] = [
            5,
            0x60, 0, 1, 0x7f,
            0x60, 1, 0x7f, 0,
            0x60, 0, 0,
            0x60, 2, 0x7f, 0x7e, 0,
            0x60, 0, 3, 0x7f, 0x7e, 0x69,
        ]
        let tags: [UInt8] = [3, 0, 1, 0, 1, 0, 3]
        // func 0: helper that throws tag 0 with 42
        let helperBody: [UInt8] = [0, 0x41, 42, 0x08, 0, 0x0b]
        // func 1: catch tag 0 across call directly into function return label (depth 0)
        let catchReturnBody: [UInt8] = [
            0,
            0x1f, 0x40, 1, 0x00, 0, 0,  // try_table () (catch 0 0 -> returns i32)
            0x10, 0,  // call helper (throws tag 0 with 42)
            0x0b,
            0x41, 99,
            0x0b,
        ]
        // func 2: catch_ref tag 2 (i32, i64) -> rethrow via exnref -> outer catch_all_ref -> catch 2
        let rethrowBody: [UInt8] = [
            1, 1, 0x69,  // 1 local of exnref
            0x02, 0x7f,  // outer block (result i32)
            0x1f, 0x40, 1, 0x00, 0, 0,  // outer try_table (catch 0 0)
            0x02, 0x69,  // inner block (result exnref)
            0x1f, 0x40, 1, 0x03, 0,  // inner try_table (catch_all_ref 0)
            0x41, 21, 0x08, 0,  // throw 0 with 21
            0x0b,  // end inner try_table
            0x00,  // unreachable
            0x0b,  // end inner block
            0x21, 0,  // local.set 0
            0x20, 0, 0x0a,  // local.get 0; throw_ref
            0x0b,  // end outer try_table
            0x41, 0,  // normal path
            0x0b,  // end outer block
            0x0b,  // end func
        ]
        // func 3: distinct tag identity (tag 1 must NOT match catch for tag 0; catch_all catches it)
        let tagIdentityBody: [UInt8] = [
            0,
            0x02, 0x40,  // block () for catch_all
            0x02, 0x7f,  // block (result i32) for catch 0
            0x1f, 0x40, 2, 0x00, 0, 0, 0x02, 1,  // (catch 0 0) (catch_all 1)
            0x41, 5, 0x08, 1,  // throw tag 1
            0x0b,
            0x41, 1, 0x0b,  // normal return 1
            0x0f,  // catch 0 returned i32 -> return
            0x0b,
            0x41, 0xcd, 0x00,  // catch_all landed here (77 in signed LEB128)
            0x0b,
        ]
        // func 4: uncaught exception traps with WebAssemblyTrap.unhandledException
        let uncaughtBody: [UInt8] = [0, 0x10, 0, 0x41, 0, 0x0b]
        // func 5: throw_ref on null traps with WebAssemblyTrap.nullReference
        let throwNullBody: [UInt8] = [0, 0xd0, 0x69, 0x0a, 0x41, 0, 0x0b]
        // func 6: catch_ref on multi-value tag 2 (i32, i64) returns i32 + i64.to_i32 + (exn != null ? 1 : 0)
        // type 4: () -> (i32, i64, exnref)
        let catchRefBody: [UInt8] = [
            1, 1, 0x7f,  // 1 local of i32
            0x02, 4,  // block (type 4: () -> (i32, i64, exnref))
            0x1f, 0x40, 1, 0x01, 2, 0,  // try_table (catch_ref 2 0)
            0x41, 10, 0x42, 30, 0x08, 2,  // throw tag 2 with (10, 30)
            0x0b,
            0x00,
            0x0b,
            0xd1, 0x45, 0x21, 0,  // ref.is_null; i32.eqz; local.set 0
            0xa7,  // i32.wrap_i64
            0x6a,  // i32.add
            0x20, 0, 0x6a,  // local.get 0; i32.add
            0x0b,
        ]

        let exports: [UInt8] = [
            6,
            1, 97, 0, 1,  // "a": catchReturn
            1, 98, 0, 2,  // "b": rethrow
            1, 99, 0, 3,  // "c": tagIdentity
            1, 100, 0, 4,  // "d": uncaught
            1, 101, 0, 5,  // "e": throwNull
            1, 102, 0, 6,  // "f": catchRef
        ]
        let module = try wasmTestModule([
            (1, types),
            (3, [7, 2, 0, 0, 0, 0, 0, 0]),
            (13, tags),
            (7, exports),
            (
                10,
                wasmCode([
                    helperBody, catchReturnBody, rethrowBody, tagIdentityBody, uncaughtBody, throwNullBody,
                    catchRefBody,
                ])
            ),
        ])
        let instance = try WebAssemblyInstance(module: module)
        #expect(try instance.call("a") == [.i32(42)])
        #expect(try instance.call("b") == [.i32(21)])
        #expect(try instance.call("c") == [.i32(77)])
        #expect(throws: WebAssemblyTrap.unhandledException) { try instance.call("d") }
        #expect(throws: WebAssemblyTrap.nullReference) { try instance.call("e") }
        #expect(try instance.call("f") == [.i32(41)])
        // Null exnref stays distinct from anyref.
        #expect(WebAssemblyValue.null(.exception, types: []) == .exception(nil))
        #expect(WebAssemblyValue.exception(nil).matches(.nullable(.exception), in: []))
        #expect(!WebAssemblyValue.exception(nil).matches(.nullable(.any), in: []))
        #expect(!WebAssemblyValue.gc(nil).matches(.nullable(.exception), in: []))
    }

    private func function(signature: [UInt8] = [0x60, 0, 0], body: [UInt8]) throws
        -> WebAssemblyValidatedModule
    {
        try wasmTestModule([
            (1, [1] + signature), (3, [1, 0]), (7, [1, 1, 102, 0, 0]), (10, wasmCode([body])),
        ])
    }
}
