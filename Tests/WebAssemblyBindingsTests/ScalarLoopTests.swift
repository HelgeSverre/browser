import JavaScript
import Testing
import WebAssembly

struct ScalarLoopTests {
    // f(src, dst, count) adds 1.5 times each signed byte at src+1 to a
    // sequence of f32s at dst. The loop ends with ++i < count, br_if 0.
    private static let bytes: [UInt8] = [
        0, 97, 115, 109, 1, 0, 0, 0,
        1, 7, 1, 96, 3, 127, 127, 127, 0,
        3, 2, 1, 0, 5, 3, 1, 0, 1,
        7, 9, 2, 1, 109, 2, 0, 1, 102, 0, 0,
        10, 61, 1, 59, 1, 1, 127, 3, 64,
        32, 1, 32, 0, 44, 0, 1, 65, 3, 108, 178,
        67, 0, 0, 0, 63, 148, 32, 1, 42, 2, 0, 146, 56, 2, 0,
        32, 0, 65, 1, 106, 33, 0, 32, 1, 65, 4, 106, 33, 1,
        32, 3, 65, 1, 106, 34, 3, 32, 2, 72, 13, 0, 11, 11,
    ]

    @Test(
        "Scalar loops preserve signed arithmetic, unaligned memory and exact traps",
        arguments: [JSJITMode.off, .force]
    )
    func scalarMemory(_ mode: JSJITMode) throws {
        let context = JSContext(limits: .init(jitMode: mode))
        let allocator = context.makeWasmCodeAllocator()
        if mode == .off { #expect(allocator == nil) }
        var compiled = false
        var cancelAfterEntry = false
        var entered = false
        let execution = WebAssemblyExecutionContext(
            limits: .init(),
            makeCodeAllocator: {
                guard let allocator else { return nil }
                return { words in
                    let pointer = allocator(words)
                    compiled = pointer != nil
                    return pointer
                }
            },
            isCancelled: {
                guard cancelAfterEntry else { return false }
                defer { entered = true }
                return entered
            }
        )
        let module = try WebAssemblyModule(bytes: Self.bytes).validate()
        let vm = try WebAssemblyInstance(module: module, execution: execution, imports: { _ in nil })
        guard case .memory(let memory) = vm.export("m") else {
            Issue.record("Missing memory")
            return
        }
        try memory.write([0x80, 3], at: 1)
        func run(_ src: Int32, _ dst: Int32) throws {
            _ = try vm.call("f", arguments: [.i32(src), .i32(dst), .i32(2)])
        }
        try run(0, 9)
        #expect(compiled == (allocator != nil))
        #expect(try memory.read(at: 9, count: 8) == [0, 0, 64, 195, 0, 0, 144, 64])  // -192, 4.5
        #expect(throws: WebAssemblyTrap.memoryOutOfBounds) { try run(-1, 9) }
        #expect(throws: WebAssemblyTrap.memoryOutOfBounds) { try run(0, 65532) }
        #expect(try memory.read(at: 65532, count: 4) == [0, 0, 64, 195])
        try run(0, 9)
        #expect(try memory.read(at: 9, count: 8) == [0, 0, 192, 195, 0, 0, 16, 65])  // -384, 9

        cancelAfterEntry = true
        #expect(throws: WebAssemblyTrap.cancelled) {
            _ = try vm.call("f", arguments: [.i32(0), .i32(128), .i32(1000)])
        }
        #expect(try memory.read(at: 128, count: 4) == [0, 0, 64, 195])
    }

    @Test(
        "Repeated signed loads observe local writes and trap after earlier stores",
        arguments: [JSJITMode.off, .force]
    )
    func repeatedLoads(_ mode: JSJITMode) throws {
        // One iteration stores signed bytes from src+1 and src+5, assigns
        // src = next, then stores the byte at the new src+1.
        let bytes: [UInt8] = [
            0, 97, 115, 109, 1, 0, 0, 0,
            1, 6, 1, 96, 2, 127, 127, 0,
            3, 2, 1, 0, 5, 3, 1, 0, 1,
            7, 9, 2, 1, 109, 2, 0, 1, 102, 0, 0,
            10, 45, 1, 43, 0, 3, 64,
            65, 0, 32, 0, 44, 0, 1, 54, 2, 0,
            65, 4, 32, 0, 44, 0, 5, 54, 2, 0,
            32, 1, 33, 0, 65, 8, 32, 0, 44, 0, 1, 54, 2, 0,
            65, 0, 13, 0, 11, 11,
        ]
        let context = JSContext(limits: .init(jitMode: mode))
        let execution = WebAssemblyExecutionContext(
            limits: .init(),
            makeCodeAllocator: { context.makeWasmCodeAllocator() },
            isCancelled: { false }
        )
        let module = try WebAssemblyModule(bytes: bytes).validate()
        let vm = try WebAssemblyInstance(module: module, execution: execution, imports: { _ in nil })
        guard case .memory(let memory) = vm.export("m") else {
            Issue.record("Missing memory")
            return
        }
        try memory.write([7, 9, 0, 0, 0xfe], at: 65531)
        func run(_ src: Int32, _ next: Int32) throws {
            _ = try vm.call("f", arguments: [.i32(src), .i32(next)])
        }
        try run(65530, 65531)
        #expect(try memory.read(at: 0, count: 12) == [7, 0, 0, 0, 254, 255, 255, 255, 9, 0, 0, 0])
        #expect(throws: WebAssemblyTrap.memoryOutOfBounds) { try run(65531, 65530) }
        #expect(try memory.read(at: 0, count: 4) == [9, 0, 0, 0])
        #expect(throws: WebAssemblyTrap.memoryOutOfBounds) { try run(65530, -1) }
    }
}
