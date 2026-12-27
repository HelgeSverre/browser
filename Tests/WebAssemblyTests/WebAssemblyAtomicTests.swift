import Testing

@testable import WebAssembly

@Suite("WebAssembly threads and atomics")
struct WebAssemblyAtomicTests {
    @Test(
        "shared memory limits decode for 32-bit and 64-bit memories and reject missing maximum or shared tables"
    )
    func sharedLimitsValidation() throws {
        // 32-bit shared memory (flags 0x03, min 1, max 2)
        let shared32 = try wasmTestModule([(5, [1, 0x03, 1, 2])])
        let mem32 = shared32.segments.memories[0].limits
        #expect(mem32.minimum == 1)
        #expect(mem32.maximum == 2)
        #expect(!mem32.uses64BitAddresses)
        #expect(mem32.isShared)

        // 64-bit shared memory (flags 0x07, min 1, max 4)
        let shared64 = try wasmTestModule([(5, [1, 0x07, 1, 4])])
        let mem64 = shared64.segments.memories[0].limits
        #expect(mem64.minimum == 1)
        #expect(mem64.maximum == 4)
        #expect(mem64.uses64BitAddresses)
        #expect(mem64.isShared)

        // Shared without maximum (0x02 and 0x06) must fail
        #expect(throws: WebAssemblyBinaryError.invalidLimitsFlags(0x02)) {
            _ = try wasmTestModule([(5, [1, 0x02, 1])])
        }
        #expect(throws: WebAssemblyBinaryError.invalidLimitsFlags(0x06)) {
            _ = try wasmTestModule([(5, [1, 0x06, 1])])
        }

        // Tables cannot be shared (0x03 and 0x07)
        #expect(throws: WebAssemblyBinaryError.invalidLimitsFlags(0x03)) {
            _ = try wasmTestModule([(4, [1, 0x70, 0x03, 1, 2])])
        }
        #expect(throws: WebAssemblyBinaryError.invalidLimitsFlags(0x07)) {
            _ = try wasmTestModule([(4, [1, 0x70, 0x07, 1, 2])])
        }
        // Imported tables cannot be shared either
        #expect(throws: WebAssemblyBinaryError.invalidLimitsFlags(0x03)) {
            _ = try wasmTestModule([(2, [1, 1, 0x6d, 1, 0x74, 1, 0x70, 0x03, 1, 2])])
        }
    }

    @Test("shared memory import matching requires exact sharedness")
    func sharedMemoryImportLinking() throws {
        let importShared = try wasmTestModule([
            (2, [1, 1, 0x6d, 1, 0x61, 2, 0x03, 1, 4])
        ])
        let importUnshared = try wasmTestModule([
            (2, [1, 1, 0x6d, 1, 0x61, 2, 0x01, 1, 4])
        ])

        let sharedMem = try WebAssemblyMemoryInstance(minimum: 1, maximum: 4, isShared: true)
        let unsharedMem = try WebAssemblyMemoryInstance(minimum: 1, maximum: 4, isShared: false)

        _ = try WebAssemblyInstance(module: importShared, imports: { _ in .memory(sharedMem) })
        _ = try WebAssemblyInstance(module: importUnshared, imports: { _ in .memory(unsharedMem) })

        #expect(throws: WebAssemblyLinkError.incompatibleImport(module: "m", name: "a")) {
            _ = try WebAssemblyInstance(module: importShared, imports: { _ in .memory(unsharedMem) })
        }
        #expect(throws: WebAssemblyLinkError.incompatibleImport(module: "m", name: "a")) {
            _ = try WebAssemblyInstance(module: importUnshared, imports: { _ in .memory(sharedMem) })
        }
        // Constructing a shared memory without maximum fails
        #expect(throws: WebAssemblyLinkError.resourceLimit) {
            _ = try WebAssemblyMemoryInstance(minimum: 1, maximum: nil, isShared: true)
        }
    }

    @Test(
        "atomic instruction validation enforces exact natural alignment, fence immediate, and known opcodes"
    )
    func atomicValidationRules() throws {
        // Under-aligned (align=1 on i32.atomic.load which requires align=2) must fail
        #expect(throws: WebAssemblyValidationError.invalidAlignment) {
            _ = try wasmTestModule([
                (1, [1, 0x60, 1, 0x7f, 1, 0x7f]),
                (3, [1, 0]),
                (5, [1, 0x03, 1, 2]),
                (10, wasmCode([[0, 0x20, 0, 0xfe, 0x10, 1, 0, 0x0b]])),
            ])
        }
        // Over-aligned (align=3 on i32.atomic.load) must fail
        #expect(throws: WebAssemblyValidationError.invalidAlignment) {
            _ = try wasmTestModule([
                (1, [1, 0x60, 1, 0x7f, 1, 0x7f]),
                (3, [1, 0]),
                (5, [1, 0x03, 1, 2]),
                (10, wasmCode([[0, 0x20, 0, 0xfe, 0x10, 3, 0, 0x0b]])),
            ])
        }
        // atomic.fence with non-zero reserved immediate must fail
        #expect(throws: WebAssemblyValidationError.self) {
            _ = try wasmTestModule([
                (1, [1, 0x60, 0, 0]),
                (3, [1, 0]),
                (10, wasmCode([[0, 0xfe, 0x03, 0x01, 0x0b]])),
            ])
        }
        // atomic.fence without any memory declared is valid and executes cleanly
        let fenceOnly = try wasmTestModule([
            (1, [1, 0x60, 0, 1, 0x7f]),
            (3, [1, 0]),
            (7, [1, 1, 0x66, 0, 0]),
            (10, wasmCode([[0, 0xfe, 0x03, 0x00, 0x41, 7, 0x0b]])),
        ])
        #expect(try WebAssemblyInstance(module: fenceOnly).call("f") == [.i32(7)])

        // Unknown 0xfe sub-opcodes (hole 0x04 and beyond 0x4e) fail validation
        for badOpcode: UInt8 in [0x04, 0x0f, 0x4f] {
            #expect(throws: WebAssemblyValidationError.self) {
                _ = try wasmTestModule([
                    (1, [1, 0x60, 0, 0]),
                    (3, [1, 0]),
                    (5, [1, 0x03, 1, 2]),
                    (10, wasmCode([[0, 0xfe, badOpcode, 0x0b]])),
                ])
            }
        }
    }

    @Test("atomic loads and stores handle 8/16/32/64-bit widths with zero extension and offset")
    func atomicLoadStore() throws {
        // Functions:
        // s32(addr, val), l32(addr), s64(addr, val), l64(addr)
        // s8(addr, val), l8u(addr), s16(addr, val), l16u(addr)
        // s64_32(addr, val), l64_32u(addr), l64_16u(addr), l64_8u(addr)
        let module = try wasmTestModule([
            (
                1,
                [
                    4,
                    0x60, 2, 0x7f, 0x7f, 0,  // 0: (i32, i32) -> ()
                    0x60, 1, 0x7f, 1, 0x7f,  // 1: (i32) -> i32
                    0x60, 2, 0x7f, 0x7e, 0,  // 2: (i32, i64) -> ()
                    0x60, 1, 0x7f, 1, 0x7e,  // 3: (i32) -> i64
                ]
            ),
            (3, [12, 0, 1, 2, 3, 0, 1, 0, 1, 2, 3, 3, 3]),
            (5, [1, 0x03, 1, 2]),
            (
                7,
                encodeExports([
                    ("s32", 0), ("l32", 1), ("s64", 2), ("l64", 3),
                    ("s8", 4), ("l8u", 5), ("s16", 6), ("l16u", 7),
                    ("s64_32", 8), ("l64_32u", 9), ("l64_16u", 10), ("l64_8u", 11),
                ])
            ),
            (
                10,
                wasmCode([
                    [0, 0x20, 0, 0x20, 1, 0xfe, 0x17, 2, 0, 0x0b],  // i32.atomic.store
                    [0, 0x20, 0, 0xfe, 0x10, 2, 0, 0x0b],  // i32.atomic.load
                    [0, 0x20, 0, 0x20, 1, 0xfe, 0x18, 3, 0, 0x0b],  // i64.atomic.store
                    [0, 0x20, 0, 0xfe, 0x11, 3, 0, 0x0b],  // i64.atomic.load
                    [0, 0x20, 0, 0x20, 1, 0xfe, 0x19, 0, 0, 0x0b],  // i32.atomic.store8
                    [0, 0x20, 0, 0xfe, 0x12, 0, 0, 0x0b],  // i32.atomic.load8_u
                    [0, 0x20, 0, 0x20, 1, 0xfe, 0x1a, 1, 0, 0x0b],  // i32.atomic.store16
                    [0, 0x20, 0, 0xfe, 0x13, 1, 0, 0x0b],  // i32.atomic.load16_u
                    [0, 0x20, 0, 0x20, 1, 0xfe, 0x1d, 2, 0, 0x0b],  // i64.atomic.store32
                    [0, 0x20, 0, 0xfe, 0x16, 2, 0, 0x0b],  // i64.atomic.load32_u
                    [0, 0x20, 0, 0xfe, 0x15, 1, 0, 0x0b],  // i64.atomic.load16_u
                    [0, 0x20, 0, 0xfe, 0x14, 0, 0, 0x0b],  // i64.atomic.load8_u
                ])
            ),
        ])

        let instance = try WebAssemblyInstance(module: module)
        _ = try instance.call("s32", arguments: [.i32(0), .i32(Int32(bitPattern: 0xdead_beef))])
        #expect(try instance.call("l32", arguments: [.i32(0)]) == [.i32(Int32(bitPattern: 0xdead_beef))])
        #expect(try instance.call("l8u", arguments: [.i32(0)]) == [.i32(0xef)])
        #expect(try instance.call("l16u", arguments: [.i32(0)]) == [.i32(0xbeef)])
        #expect(try instance.call("l64_8u", arguments: [.i32(3)]) == [.i64(0xde)])
        #expect(try instance.call("l64_16u", arguments: [.i32(2)]) == [.i64(0xdead)])
        #expect(try instance.call("l64_32u", arguments: [.i32(0)]) == [.i64(0xdead_beef)])

        _ = try instance.call("s64", arguments: [.i32(16), .i64(Int64(bitPattern: 0x0123_4567_89ab_cdef))])
        #expect(
            try instance.call("l64", arguments: [.i32(16)]) == [
                .i64(Int64(bitPattern: 0x0123_4567_89ab_cdef))
            ]
        )

        _ = try instance.call("s8", arguments: [.i32(24), .i32(0x1ab)])
        #expect(try instance.call("l8u", arguments: [.i32(24)]) == [.i32(0xab)])
        _ = try instance.call("s16", arguments: [.i32(26), .i32(0x5_cdef)])
        #expect(try instance.call("l16u", arguments: [.i32(26)]) == [.i32(0xcdef)])
        _ = try instance.call(
            "s64_32",
            arguments: [.i32(32), .i64(Int64(bitPattern: 0x1111_2222_ffff_0001))]
        )
        #expect(try instance.call("l64_32u", arguments: [.i32(32)]) == [.i64(0xffff_0001)])
    }

    @Test("atomic RMW operations return prior zero-extended value and wrap within storage width")
    func atomicRMWAndCmpxchg() throws {
        // Test i32.rmw.{add,sub,and,or,xor,xchg,cmpxchg}, i32.rmw8.add_u wraparound,
        // i64.rmw.add, and sub-word i64.rmw16.cmpxchg_u ignoring high bits of expected.
        let module = try wasmTestModule([
            (
                1,
                [
                    4,
                    0x60, 2, 0x7f, 0x7f, 1, 0x7f,  // 0: (i32, i32) -> i32
                    0x60, 3, 0x7f, 0x7f, 0x7f, 1, 0x7f,  // 1: (i32, i32, i32) -> i32
                    0x60, 2, 0x7f, 0x7e, 1, 0x7e,  // 2: (i32, i64) -> i64
                    0x60, 3, 0x7f, 0x7e, 0x7e, 1, 0x7e,  // 3: (i32, i64, i64) -> i64
                ]
            ),
            (3, [10, 0, 0, 0, 0, 0, 0, 1, 0, 2, 3]),
            (5, [1, 0x03, 1, 2]),
            (
                7,
                encodeExports([
                    ("add32", 0), ("sub32", 1), ("and32", 2), ("or32", 3),
                    ("xor32", 4), ("xchg32", 5), ("cmpxchg32", 6),
                    ("add8", 7), ("add64", 8), ("cmpxchg16_64", 9),
                ])
            ),
            (
                10,
                wasmCode([
                    [0, 0x20, 0, 0x20, 1, 0xfe, 0x1e, 2, 0, 0x0b],  // i32.atomic.rmw.add
                    [0, 0x20, 0, 0x20, 1, 0xfe, 0x25, 2, 0, 0x0b],  // i32.atomic.rmw.sub
                    [0, 0x20, 0, 0x20, 1, 0xfe, 0x2c, 2, 0, 0x0b],  // i32.atomic.rmw.and
                    [0, 0x20, 0, 0x20, 1, 0xfe, 0x33, 2, 0, 0x0b],  // i32.atomic.rmw.or
                    [0, 0x20, 0, 0x20, 1, 0xfe, 0x3a, 2, 0, 0x0b],  // i32.atomic.rmw.xor
                    [0, 0x20, 0, 0x20, 1, 0xfe, 0x41, 2, 0, 0x0b],  // i32.atomic.rmw.xchg
                    [0, 0x20, 0, 0x20, 1, 0x20, 2, 0xfe, 0x48, 2, 0, 0x0b],  // i32.atomic.rmw.cmpxchg
                    [0, 0x20, 0, 0x20, 1, 0xfe, 0x20, 0, 0, 0x0b],  // i32.atomic.rmw8.add_u
                    [0, 0x20, 0, 0x20, 1, 0xfe, 0x1f, 3, 0, 0x0b],  // i64.atomic.rmw.add
                    [0, 0x20, 0, 0x20, 1, 0x20, 2, 0xfe, 0x4d, 1, 0, 0x0b],  // i64.atomic.rmw16.cmpxchg_u
                ])
            ),
        ])

        let instance = try WebAssemblyInstance(module: module)
        #expect(try instance.call("add32", arguments: [.i32(0), .i32(10)]) == [.i32(0)])
        #expect(try instance.call("sub32", arguments: [.i32(0), .i32(3)]) == [.i32(10)])
        #expect(try instance.call("or32", arguments: [.i32(0), .i32(0x10)]) == [.i32(7)])
        #expect(try instance.call("and32", arguments: [.i32(0), .i32(0x13)]) == [.i32(0x17)])
        #expect(try instance.call("xor32", arguments: [.i32(0), .i32(0x0f)]) == [.i32(0x13)])
        #expect(try instance.call("xchg32", arguments: [.i32(0), .i32(42)]) == [.i32(0x1c)])
        // cmpxchg mismatch leaves 42 intact; match swaps to 99
        #expect(try instance.call("cmpxchg32", arguments: [.i32(0), .i32(1), .i32(77)]) == [.i32(42)])
        #expect(try instance.call("cmpxchg32", arguments: [.i32(0), .i32(42), .i32(99)]) == [.i32(42)])
        #expect(try instance.call("xchg32", arguments: [.i32(0), .i32(0)]) == [.i32(99)])

        // Sub-word 8-bit wraparound does not spill into adjacent byte
        #expect(try instance.call("add8", arguments: [.i32(8), .i32(0xff)]) == [.i32(0)])
        #expect(try instance.call("add8", arguments: [.i32(8), .i32(2)]) == [.i32(0xff)])
        #expect(try instance.call("add8", arguments: [.i32(8), .i32(0)]) == [.i32(1)])
        #expect(try instance.call("add8", arguments: [.i32(9), .i32(0)]) == [.i32(0)])

        // 64-bit RMW and sub-word 16-bit cmpxchg_u (high bits of expected must be truncated)
        #expect(try instance.call("add64", arguments: [.i32(16), .i64(0x1_0000_abcd)]) == [.i64(0)])
        #expect(
            try instance.call(
                "cmpxchg16_64",
                arguments: [.i32(16), .i64(0xdead_0000_abcd), .i64(0x9999_1234)]
            ) == [.i64(0xabcd)]
        )
        #expect(try instance.call("add64", arguments: [.i32(16), .i64(0)]) == [.i64(0x1_0000_1234)])
    }

    @Test("wait traps on unshared memory, returns not-equal or timed-out on shared memory, notify returns 0")
    func atomicWaitAndNotify() throws {
        func makeWaitNotifyModule(shared: Bool) throws -> WebAssemblyInstance {
            let memFlags: UInt8 = shared ? 0x03 : 0x01
            let module = try wasmTestModule([
                (
                    1,
                    [
                        4,
                        0x60, 2, 0x7f, 0x7f, 1, 0x7f,  // 0: notify (addr, count) -> i32
                        0x60, 3, 0x7f, 0x7f, 0x7e, 1, 0x7f,  // 1: wait32 (addr, expected, timeout) -> i32
                        0x60, 3, 0x7f, 0x7e, 0x7e, 1, 0x7f,  // 2: wait64 (addr, expected, timeout) -> i32
                        0x60, 2, 0x7f, 0x7e, 0,  // 3: store64 (addr, val) -> ()
                    ]
                ),
                (3, [4, 0, 1, 2, 3]),
                (5, [1, memFlags, 1, 2]),
                (7, encodeExports([("notify", 0), ("wait32", 1), ("wait64", 2), ("s64", 3)])),
                (
                    10,
                    wasmCode([
                        [0, 0x20, 0, 0x20, 1, 0xfe, 0x00, 2, 0, 0x0b],
                        [0, 0x20, 0, 0x20, 1, 0x20, 2, 0xfe, 0x01, 2, 0, 0x0b],
                        [0, 0x20, 0, 0x20, 1, 0x20, 2, 0xfe, 0x02, 3, 0, 0x0b],
                        [0, 0x20, 0, 0x20, 1, 0xfe, 0x18, 3, 0, 0x0b],
                    ])
                ),
            ])
            return try WebAssemblyInstance(module: module)
        }

        let shared = try makeWaitNotifyModule(shared: true)
        _ = try shared.call("s64", arguments: [.i32(8), .i64(0x1122_3344_5566_7788)])
        #expect(try shared.call("notify", arguments: [.i32(8), .i32(1)]) == [.i32(0)])
        #expect(try shared.call("wait32", arguments: [.i32(8), .i32(0), .i64(0)]) == [.i32(1)])
        #expect(try shared.call("wait32", arguments: [.i32(8), .i32(0x5566_7788), .i64(0)]) == [.i32(2)])
        #expect(try shared.call("wait64", arguments: [.i32(8), .i64(0), .i64(0)]) == [.i32(1)])
        #expect(
            try shared.call("wait64", arguments: [.i32(8), .i64(0x1122_3344_5566_7788), .i64(0)])
                == [.i32(2)]
        )

        let unshared = try makeWaitNotifyModule(shared: false)
        // notify on unshared memory returns 0
        #expect(try unshared.call("notify", arguments: [.i32(0), .i32(1)]) == [.i32(0)])
        // wait32 and wait64 on unshared memory must trap
        #expect(throws: WebAssemblyTrap.self) {
            _ = try unshared.call("wait32", arguments: [.i32(0), .i32(0), .i64(0)])
        }
        #expect(throws: WebAssemblyTrap.self) {
            _ = try unshared.call("wait64", arguments: [.i32(0), .i64(0), .i64(0)])
        }
    }

    @Test("atomic instructions trap on unaligned effective addresses and out-of-bounds accesses")
    func atomicAlignmentAndBoundsTraps() throws {
        // load32 with offset=3 so addr=1 => ea=4 (aligned), addr=2 => ea=5 (unaligned)
        let module = try wasmTestModule([
            (1, [2, 0x60, 1, 0x7f, 1, 0x7f, 0x60, 1, 0x7f, 1, 0x7e]),
            (3, [2, 0, 1]),
            (5, [1, 0x03, 1, 1]),
            (7, encodeExports([("l32_off3", 0), ("l64", 1)])),
            (
                10,
                wasmCode([
                    [0, 0x20, 0, 0xfe, 0x10, 2, 3, 0x0b],
                    [0, 0x20, 0, 0xfe, 0x11, 3, 0, 0x0b],
                ])
            ),
        ])
        let instance = try WebAssemblyInstance(module: module)
        // Effective address 1 + 3 = 4 is aligned
        #expect(try instance.call("l32_off3", arguments: [.i32(1)]) == [.i32(0)])
        // Effective address 2 + 3 = 5 is unaligned
        #expect(throws: WebAssemblyTrap.memoryOutOfBounds) {
            _ = try instance.call("l32_off3", arguments: [.i32(2)])
        }
        // Effective address 4 is unaligned for 8-byte atomic load
        #expect(throws: WebAssemblyTrap.memoryOutOfBounds) {
            _ = try instance.call("l64", arguments: [.i32(4)])
        }
        // Out of bounds at end of 1-page memory (65536 - 4 = 65532 is too close for 8 bytes)
        #expect(throws: WebAssemblyTrap.memoryOutOfBounds) {
            _ = try instance.call("l64", arguments: [.i32(65536)])
        }
    }

    @Test("atomic instructions support multi-memory and memory64 addressing")
    func atomicMultiMemoryAndMemory64() throws {
        // Memory 0: 32-bit shared (min 1, max 1)
        // Memory 1: 64-bit shared (min 1, max 2)
        // f(addr64, val) -> atomic.rmw.add on memory 1 (memarg flag 0x40 | 2 = 0x42, memidx 1, offset 8)
        let module = try wasmTestModule([
            (1, [1, 0x60, 2, 0x7e, 0x7f, 1, 0x7f]),
            (3, [1, 0]),
            (5, [2, 0x03, 1, 1, 0x07, 1, 2]),
            (7, encodeExports([("add_m1", 0)])),
            (
                10,
                wasmCode([
                    [0, 0x20, 0, 0x20, 1, 0xfe, 0x1e, 0x42, 1, 8, 0x0b]
                ])
            ),
        ])
        let instance = try WebAssemblyInstance(module: module)
        #expect(try instance.call("add_m1", arguments: [.i64(16), .i32(5)]) == [.i32(0)])
        #expect(try instance.call("add_m1", arguments: [.i64(16), .i32(7)]) == [.i32(5)])
        #expect(try instance.call("add_m1", arguments: [.i64(16), .i32(0)]) == [.i32(12)])
        // Memory 1 unaligned i64 address traps
        #expect(throws: WebAssemblyTrap.memoryOutOfBounds) {
            _ = try instance.call("add_m1", arguments: [.i64(17), .i32(1)])
        }
    }

    private func encodeExports(_ items: [(String, UInt8)]) -> [UInt8] {
        var bytes: [UInt8] = [UInt8(items.count)]
        for (name, index) in items {
            let utf8 = Array(name.utf8)
            bytes.append(UInt8(utf8.count))
            bytes.append(contentsOf: utf8)
            bytes.append(0)
            bytes.append(index)
        }
        return bytes
    }
}
