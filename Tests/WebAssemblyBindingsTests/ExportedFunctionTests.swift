import JavaScript
import Testing
import WebAssemblyBindings

struct ExportedFunctionTests {
    @Test("An exported function is named after its index")
    func exportNames() throws {
        let context = JSContext()
        let host = WebAssemblyHost(context: context) { _, _, _ in }
        defer { withExtendedLifetime(host) {} }
        // Two empty functions, of which the second is exported as "f".
        try context.evaluate(
            """
            const f = new WebAssembly.Instance(new WebAssembly.Module(new Uint8Array([
                0, 97, 115, 109, 1, 0, 0, 0,
                1, 4, 1, 96, 0, 0,
                3, 3, 2, 0, 0,
                7, 5, 1, 1, 102, 0, 1,
                10, 7, 2, 2, 0, 11, 2, 0, 11
            ]))).exports.f;
            """
        )
        #expect(try context.evaluate("f.name").description == "1")
        #expect(try context.evaluate("String(f)").description == "function 1() { [native code] }")
    }
}
