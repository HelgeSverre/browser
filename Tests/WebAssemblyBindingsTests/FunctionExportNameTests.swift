import JavaScript
import Testing
import WebAssemblyBindings

struct FunctionExportNameTests {
    @Test("Exported funcref values use their module function index as name without imports")
    func funcrefNameWithoutImports() throws {
        let context = JSContext()
        let host = WebAssemblyHost(context: context) { _, _, _ in }
        defer { withExtendedLifetime(host) {} }
        // 0 imports; def0 (mod idx 0): () -> (), def1 (mod idx 1): () -> funcref returning ref.func 0.
        // Exports table "t" ([0]), global "g" (ref.func 0), and "r" (def1).
        let bytes: [UInt8] = [
            0, 0x61, 0x73, 0x6d, 1, 0, 0, 0,
            1, 8, 2, 0x60, 0, 0, 0x60, 0, 1, 0x70,
            3, 3, 2, 0, 1,
            4, 4, 1, 0x70, 0, 1,
            6, 6, 1, 0x70, 0, 0xD2, 0, 0x0B,
            7, 13, 3, 1, 116, 1, 0, 1, 103, 3, 0, 1, 114, 0, 1,
            9, 7, 1, 0, 0x41, 0, 0x0B, 1, 0,
            10, 9, 2, 2, 0, 0x0B, 4, 0, 0xD2, 0, 0x0B,
        ]
        context.setGlobal("bytes", value: try context.makeArrayBuffer(copying: bytes))
        #expect(
            try context.evaluate(
                """
                const instance = new WebAssembly.Instance(new WebAssembly.Module(bytes));
                const fromTable = instance.exports.t.get(0);
                const fromGlobal = instance.exports.g.value;
                const fromCall = instance.exports.r();
                [fromTable.name, fromGlobal.name, fromCall.name, fromTable === fromGlobal, fromTable === fromCall].join(",") === "0,0,0,true,true";
                """
            ).isTruthy
        )
    }

    @Test("Exported funcref values include imported function count in their module function index name")
    func funcrefNameWithImports() throws {
        let context = JSContext()
        let host = WebAssemblyHost(context: context) { _, _, _ in }
        defer { withExtendedLifetime(host) {} }
        // 1 import e.i (mod idx 0); def0 (mod idx 1), def1 (mod idx 2), def2 (mod idx 3 -> returns ref.func 1).
        // Exports table "t" ([1, 2]), global "g" (ref.func 2), and "r" (def2).
        let bytes: [UInt8] = [
            0, 0x61, 0x73, 0x6d, 1, 0, 0, 0,
            1, 8, 2, 0x60, 0, 0, 0x60, 0, 1, 0x70,
            2, 7, 1, 1, 101, 1, 105, 0, 0,
            3, 4, 3, 0, 0, 1,
            4, 4, 1, 0x70, 0, 2,
            6, 6, 1, 0x70, 0, 0xD2, 2, 0x0B,
            7, 13, 3, 1, 116, 1, 0, 1, 103, 3, 0, 1, 114, 0, 3,
            9, 8, 1, 0, 0x41, 0, 0x0B, 2, 1, 2,
            10, 12, 3, 2, 0, 0x0B, 2, 0, 0x0B, 4, 0, 0xD2, 1, 0x0B,
        ]
        context.setGlobal("bytes", value: try context.makeArrayBuffer(copying: bytes))
        #expect(
            try context.evaluate(
                """
                const instance = new WebAssembly.Instance(
                    new WebAssembly.Module(bytes),
                    { e: { i() {} } }
                );
                const first = instance.exports.t.get(0);
                const second = instance.exports.t.get(1);
                const fromGlobal = instance.exports.g.value;
                const fromCall = instance.exports.r();
                [first.name, second.name, fromGlobal.name, fromCall.name, second === fromGlobal, first === fromCall].join(",") === "1,2,2,1,true,true";
                """
            ).isTruthy
        )
    }
}
