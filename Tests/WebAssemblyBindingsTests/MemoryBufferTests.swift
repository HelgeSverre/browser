import JavaScript
import Testing
import WebAssembly
import WebAssemblyBindings

struct MemoryBufferTests {
    private func guest(_ memory: WebAssemblyMemoryInstance) throws -> WebAssemblyInstance {
        // Import and re-export e.m, exchange a byte at address 4 (f), and grow by a page count (g).
        let module = try WebAssemblyModule(bytes: [
            0, 0x61, 0x73, 0x6d, 1, 0, 0, 0,
            1, 6, 1, 0x60, 1, 0x7f, 1, 0x7f,
            2, 8, 1, 1, 101, 1, 109, 2, 0, 1,
            3, 3, 2, 0, 0,
            7, 13, 3, 1, 109, 2, 0, 1, 102, 0, 0, 1, 103, 0, 1,
            10, 23, 2,
            14, 0, 0x41, 4, 0x2d, 0, 0, 0x41, 4, 0x20, 0, 0x3a, 0, 0, 0x0b,
            6, 0, 0x20, 0, 0x40, 0, 0x0b,
        ]).validate()
        return try WebAssemblyInstance(module: module, imports: { _ in .memory(memory) })
    }

    @Test("Overlapping views share guest loads and stores while slices remain independent")
    func sharedViews() throws {
        let context = JSContext()
        let memory = try WebAssemblyMemoryInstance(minimum: 1)
        let instance = try guest(memory)
        guard case .memory(let exported) = instance.export("m") else {
            Issue.record("Missing memory export")
            return
        }
        #expect(exported === memory)
        let bridge = MemoryBuffer(exported)
        context.setGlobal("buffer", value: try bridge.buffer(in: context))
        try context.evaluate(
            """
            const bytes = new Uint8Array(buffer, 3, 3);
            const data = new DataView(buffer, 4, 2);
            data.setUint16(0, 0x1122);
            const copy = new Uint8Array(buffer.slice(4, 6));
            bytes.set(bytes.subarray(1), 0);
            """
        )
        #expect(try instance.call("f", arguments: [.i32(77)]) == [.i32(0x22)])
        #expect(try context.evaluate("bytes[1] === 77 && data.getUint8(0) === 77 && copy[0] === 17").isTruthy)
        #expect(try memory.read(at: 3, count: 3) == [17, 77, 34])
        #expect(throws: JSError.self) { try context.evaluate("data.setUint8(2, 1)") }
    }

    @Test("Only successful guest growth invalidates existing views", arguments: [Int32(0), 1])
    func guestGrowth(delta: Int32) throws {
        let context = JSContext()
        let bridge = MemoryBuffer(try WebAssemblyMemoryInstance(minimum: 1, maximum: 2))
        let instance = try guest(bridge.memory)
        context.setGlobal("initial", value: try bridge.buffer(in: context))
        try context.evaluate(
            """
            const bytes = new Uint8Array(initial);
            const data = new DataView(initial);
            bytes[0] = 9;
            """
        )
        #expect(try instance.call("g", arguments: [.i32(2)]) == [.i32(-1)])
        context.setGlobal("afterFailure", value: try bridge.buffer(in: context))
        #expect(try context.evaluate("initial === afterFailure && bytes[0] === 9").isTruthy)
        #expect(try instance.call("g", arguments: [.i32(delta)]) == [.i32(1)])
        #expect(
            try context.evaluate("initial.detached && initial.byteLength === 0 && bytes.length === 0")
                .isTruthy
        )
        #expect(throws: JSError.self) { try context.evaluate("data.setUint8(0, 3)") }
        context.setGlobal("current", value: try bridge.buffer(in: context))
        #expect(try context.evaluate("current !== initial && new Uint8Array(current)[0] === 9").isTruthy)
        #expect(try context.evaluate("current.byteLength === \((1 + Int(delta)) * 65536)").isTruthy)
    }

    @Test("A view outlives its wrapper and releases the memory on host growth")
    func hostGrowth() throws {
        let context = JSContext()
        weak var observed: WebAssemblyMemoryInstance?
        func install() throws {
            let memory = try WebAssemblyMemoryInstance(minimum: 0, maximum: 1)
            observed = memory
            let bridge = MemoryBuffer(memory)
            context.setGlobal("empty", value: try bridge.buffer(in: context))
            #expect(try context.evaluate("empty.byteLength === 0 && !empty.detached").isTruthy)
            #expect(try memory.grow(1) == 0)
            #expect(try context.evaluate("empty.detached").isTruthy)
            context.setGlobal("current", value: try bridge.buffer(in: context))
            try context.evaluate("const view = new Uint8Array(current); view[65535] = 71")
        }
        try install()
        #expect(try observed?.grow(Int.max) == -1)
        #expect(try observed?.read(at: 65535, count: 1) == [71])
        #expect(try context.evaluate("view[65535] === 71").isTruthy)
        #expect(try observed?.grow(0) == 1)
        #expect(try context.evaluate("current.detached && view[65535] === undefined").isTruthy)
        #expect(observed == nil)
    }
}
