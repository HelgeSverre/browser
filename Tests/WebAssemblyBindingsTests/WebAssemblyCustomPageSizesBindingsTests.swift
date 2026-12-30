import JavaScript
import Testing
import WebAssemblyBindings

struct WebAssemblyCustomPageSizesBindingsTests {
    @Test("Memory descriptors round trip, grow by bytes and only detach on success")
    func byteMemory() throws {
        let context = JSContext()
        let host = WebAssemblyHost(context: context) { _, _, _ in }
        defer { withExtendedLifetime(host) {} }
        let result = try context.evaluate(
            """
            const mem = new WebAssembly.Memory({initial:3, maximum:6, pageSize:1});
            const first = mem.buffer;
            new Uint8Array(first)[2] = 23;
            const previous = mem.grow(2);
            const current = mem.buffer;
            const copy = new WebAssembly.Memory(mem.type());
            let failed = false;
            try { mem.grow(2); } catch (e) { failed = e instanceof RangeError; }
            [previous, first.byteLength, current.byteLength,
             new Uint8Array(current)[2], new Uint8Array(current)[4],
             copy.type().pageSize, copy.buffer.byteLength, copy.type().maximum,
             failed, current === mem.buffer].join(",");
            """
        )
        #expect(result.description == "3,0,5,23,0,1,5,6,true,true")
    }

    @Test("Page size is a byte count for either address width")
    func pageSizeDescriptor() throws {
        let context = JSContext()
        let host = WebAssemblyHost(context: context) { _, _, _ in }
        defer { withExtendedLifetime(host) {} }
        let result = try context.evaluate(
            """
            const maximum = 18446744073709551615n;
            const wide = new WebAssembly.Memory({address:"i64", initial:2n, maximum, pageSize:1});
            const standard = new WebAssembly.Memory({initial:1});
            const invalid = [0,2,16,65535].every(pageSize => {
              try { new WebAssembly.Memory({initial:0, pageSize}); }
              catch (e) { return e instanceof RangeError; }
              return false;
            });
            [wide.grow(1n) === 2n, wide.buffer.byteLength, wide.type().minimum === 3n,
             new WebAssembly.Memory(wide.type()).type().maximum === maximum,
             standard.type().pageSize, standard.buffer.byteLength, invalid].join(",");
            """
        )
        #expect(result.description == "true,3,true,true,65536,65536,true")
    }
}
