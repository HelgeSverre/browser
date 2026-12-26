import JavaScript
import Testing
import WebAssemblyBindings

struct TypeReflectionTests {
    private func makeHost() -> (JSContext, WebAssemblyHost) {
        let context = JSContext()
        let host = WebAssemblyHost(context: context) { _, _, _ in }
        return (context, host)
    }

    private static func leb128(_ value: Int) -> [UInt8] {
        var remaining = value
        var bytes: [UInt8] = []
        repeat {
            var byte = UInt8(remaining & 0x7f)
            remaining >>= 7
            if remaining != 0 { byte |= 0x80 }
            bytes.append(byte)
        } while remaining != 0
        return bytes
    }

    private static func section(_ id: UInt8, _ payload: [UInt8]) -> [UInt8] {
        [id] + leb128(payload.count) + payload
    }

    private static func vec(_ items: [[UInt8]]) -> [UInt8] {
        leb128(items.count) + items.flatMap { $0 }
    }

    private static func name(_ text: String) -> [UInt8] {
        let utf8 = Array(text.utf8)
        return leb128(utf8.count) + utf8
    }

    private static func funcBody(_ locals: [UInt8] = [0], _ code: [UInt8]) -> [UInt8] {
        let bytes = locals + code + [0x0b]
        return leb128(bytes.count) + bytes
    }

    private static func wasmModule(_ sections: [[UInt8]]) -> [UInt8] {
        [0, 0x61, 0x73, 0x6d, 1, 0, 0, 0] + sections.flatMap { $0 }
    }

    @Test("WebAssembly.Function constructs, subclasses Function, coerces values, and reflects types")
    func wasmFunctionConstructorAndReflection() throws {
        let (context, host) = makeHost()
        defer { withExtendedLifetime(host) {} }

        let result = try context.evaluate(
            """
            function expectError(ctor, run) {
                try {
                    run();
                    return false;
                } catch (e) {
                    return e instanceof ctor;
                }
            }

            const add = new WebAssembly.Function(
                { parameters: ["i32", "i32"], results: ["i32"] },
                (a, b) => a + b + 0.9
            );
            const i64Inc = new WebAssembly.Function(
                { parameters: ["i64"], results: ["i64"] },
                (x) => x + 1n
            );
            const multi = new WebAssembly.Function(
                { parameters: ["f32", "f64"], results: ["i32", "externref"] },
                (a, b) => [a + b, { sum: a + b }]
            );
            const voidFn = new WebAssembly.Function(
                { parameters: ["funcref"], results: [] },
                (fn) => fn ? fn(2, 3) : 99
            );
            const v128Fn = new WebAssembly.Function(
                { parameters: ["v128"], results: [] },
                () => {}
            );

            class SubWasmFunction extends WebAssembly.Function {}
            const subFn = new SubWasmFunction(
                { parameters: ["i32"], results: ["i32"] },
                (x) => x * 2
            );

            const [m0, m1] = multi(1.5, 2.25);
            const tAdd = WebAssembly.Function.type(add);
            const tMulti = WebAssembly.Function.type(multi);
            const tVoid = WebAssembly.Function.type(voidFn);
            const tV128 = WebAssembly.Function.type(v128Fn);

            const propDesc = Object.getOwnPropertyDescriptor(WebAssembly, "Function");
            const protoDesc = Object.getOwnPropertyDescriptor(WebAssembly.Function, "prototype");

            [
                typeof WebAssembly.Function === "function",
                WebAssembly.Function.name === "Function",
                WebAssembly.Function.length === 2,
                Object.getPrototypeOf(WebAssembly.Function) === Function,
                Object.getPrototypeOf(WebAssembly.Function.prototype) === Function.prototype,
                WebAssembly.Function.prototype.constructor === WebAssembly.Function,
                propDesc.writable && !propDesc.enumerable && propDesc.configurable,
                !protoDesc.writable && !protoDesc.enumerable && !protoDesc.configurable,
                typeof add === "function",
                add instanceof WebAssembly.Function,
                add instanceof Function,
                Object.prototype.toString.call(add) === "[object WebAssembly.Function]",
                add.length === 2,
                add.name === "",
                add(3.7, 4.9) === 7,
                i64Inc(10n) === 11n,
                expectError(TypeError, () => i64Inc(10)),
                m0 === 3 && m1.sum === 3.75,
                voidFn(add) === undefined,
                voidFn(null) === undefined,
                expectError(TypeError, () => voidFn(() => {})),
                expectError(TypeError, () => v128Fn(0)),
                subFn instanceof SubWasmFunction,
                subFn instanceof WebAssembly.Function,
                subFn instanceof Function,
                subFn(21) === 42,
                JSON.stringify(tAdd) === JSON.stringify({ parameters: ["i32", "i32"], results: ["i32"] }),
                JSON.stringify(tMulti) === JSON.stringify({ parameters: ["f32", "f64"], results: ["i32", "externref"] }),
                JSON.stringify(tVoid) === JSON.stringify({ parameters: ["funcref"], results: [] }),
                JSON.stringify(tV128) === JSON.stringify({ parameters: ["v128"], results: [] }),
                WebAssembly.Function.type(subFn).parameters[0] === "i32",
                WebAssembly.Function.type(add) !== WebAssembly.Function.type(add),
                WebAssembly.Function.type.length === 1,
                expectError(TypeError, () => WebAssembly.Function({ parameters: [], results: [] }, () => {})),
                expectError(TypeError, () => new WebAssembly.Function(null, () => {})),
                expectError(TypeError, () => new WebAssembly.Function({ parameters: ["bad"], results: [] }, () => {})),
                expectError(TypeError, () => new WebAssembly.Function({ parameters: [], results: ["bad"] }, () => {})),
                expectError(TypeError, () => new WebAssembly.Function({ parameters: [], results: [] }, 42)),
                expectError(TypeError, () => WebAssembly.Function.type(() => {})),
                expectError(TypeError, () => WebAssembly.Function.type(null)),
                expectError(TypeError, () => WebAssembly.Function.type({})),
            ].every(Boolean);
            """
        )
        #expect(result.isTruthy)
    }

    @Test("WebAssembly.Function integrates with imports, tables, call_indirect, and exported wasm functions")
    func wasmFunctionInteroperability() throws {
        let (context, host) = makeHost()
        defer { withExtendedLifetime(host) {} }

        // Types:
        //   0: (i32, i32) -> (i32)
        //   1: (i32) -> (i32)
        // Imports: e.f (type 0), e.t (table funcref min 2)
        // Functions:
        //   1 (type 0): calls imported e.f(a, b)
        //   2 (type 0): call_indirect type 0 on table 0 at index 0 with (a, b)
        //   3 (type 1): call_indirect type 1 on table 0 at index 1 with (a)
        let bytes = Self.wasmModule([
            Self.section(
                1,
                Self.vec([
                    [0x60, 2, 0x7f, 0x7f, 1, 0x7f],
                    [0x60, 1, 0x7f, 1, 0x7f],
                ])
            ),
            Self.section(
                2,
                Self.vec([
                    Self.name("e") + Self.name("f") + [0, 0],
                    Self.name("e") + Self.name("t") + [1, 0x70, 0, 2],
                ])
            ),
            Self.section(3, [3, 0, 0, 1]),
            Self.section(
                7,
                Self.vec([
                    Self.name("callImport") + [0, 1],
                    Self.name("callIndirect0") + [0, 2],
                    Self.name("callIndirect1") + [0, 3],
                ])
            ),
            Self.section(
                10,
                Self.vec([
                    Self.funcBody([0], [0x20, 0, 0x20, 1, 0x10, 0]),
                    Self.funcBody([0], [0x20, 0, 0x20, 1, 0x41, 0, 0x11, 0, 0]),
                    Self.funcBody([0], [0x20, 0, 0x41, 1, 0x11, 1, 0]),
                ])
            ),
        ])
        context.setGlobal("bytes", value: try context.makeArrayBuffer(copying: bytes))

        let result = try context.evaluate(
            """
            const mod = new WebAssembly.Module(bytes);
            const table = new WebAssembly.Table({ element: "funcref", initial: 2 });
            const binaryFn = new WebAssembly.Function(
                { parameters: ["i32", "i32"], results: ["i32"] },
                (a, b) => a * 10 + b
            );
            const unaryFn = new WebAssembly.Function(
                { parameters: ["i32"], results: ["i32"] },
                (x) => x + 100
            );
            table.set(0, binaryFn);
            table.set(1, unaryFn);

            const inst = new WebAssembly.Instance(mod, { e: { f: binaryFn, t: table } });

            let linkFailed = false;
            try {
                new WebAssembly.Instance(mod, { e: { f: unaryFn, t: table } });
            } catch (e) {
                linkFailed = e instanceof WebAssembly.LinkError;
            }

            // Put mismatched signature in slot 1 and verify call_indirect traps.
            table.set(1, binaryFn);
            let indirectTrapped = false;
            try {
                inst.exports.callIndirect1(5);
            } catch (e) {
                indirectTrapped = e instanceof WebAssembly.RuntimeError;
            }
            table.set(1, unaryFn);

            const exportedType = WebAssembly.Function.type(inst.exports.callImport);

            [
                inst.exports.callImport instanceof WebAssembly.Function,
                inst.exports.callImport instanceof Function,
                inst.exports.callImport(4, 2) === 42,
                inst.exports.callIndirect0(3, 7) === 37,
                inst.exports.callIndirect1(5) === 105,
                table.get(0) === binaryFn,
                table.get(1) === unaryFn,
                linkFailed,
                indirectTrapped,
                JSON.stringify(exportedType) === JSON.stringify({ parameters: ["i32", "i32"], results: ["i32"] }),
            ].every(Boolean);
            """
        )
        #expect(result.isTruthy)
    }

    @Test(
        "Memory, Table, Global, and Tag .prototype.type() reflect types, growth, and round-trip descriptors"
    )
    func storageAndTagTypeReflection() throws {
        let (context, host) = makeHost()
        defer { withExtendedLifetime(host) {} }

        let result = try context.evaluate(
            """
            function expectTypeError(run) {
                try {
                    run();
                    return false;
                } catch (e) {
                    return e instanceof TypeError;
                }
            }

            // Memory: i32 unbounded, i32 bounded + growth, i64 bounded, minimum descriptor alias
            const memUnbounded = new WebAssembly.Memory({ initial: 1 });
            const memBounded = new WebAssembly.Memory({ minimum: 2, maximum: 5 });
            const tMemBefore = memBounded.type();
            memBounded.grow(1);
            const tMemAfter = memBounded.type();
            const memRoundTrip = new WebAssembly.Memory(tMemAfter);
            const mem64 = new WebAssembly.Memory({ initial: 1n, maximum: 4n, address: "i64" });
            const tMem64 = mem64.type();

            // Table: funcref/anyfunc, externref, bounded + growth, i64, minimum descriptor alias
            const tblFunc = new WebAssembly.Table({ element: "anyfunc", initial: 2, maximum: 6 });
            const tTblBefore = tblFunc.type();
            tblFunc.grow(2);
            const tTblAfter = tblFunc.type();
            const tblRoundTrip = new WebAssembly.Table(tTblAfter);
            const tblExt = new WebAssembly.Table({ element: "externref", minimum: 1 });
            const tTblExt = tblExt.type();
            const tbl64 = new WebAssembly.Table({ element: "funcref", initial: 1n, maximum: 3n, address: "i64" });
            const tTbl64 = tbl64.type();

            // Global: immutable & mutable across value types including GC reference types
            const gI32 = new WebAssembly.Global({ value: "i32", mutable: false }, 7);
            const gI64 = new WebAssembly.Global({ value: "i64", mutable: true }, 9n);
            const gFunc = new WebAssembly.Global({ value: "anyfunc", mutable: true });
            const gExt = new WebAssembly.Global({ value: "externref", mutable: false }, {});
            const gAnyDefault = new WebAssembly.Global({ value: "anyref", mutable: true });
            gAnyDefault.value = 5;
            const gAnyInit = new WebAssembly.Global({ value: "anyref", mutable: true }, 5);
            const gI31 = new WebAssembly.Global({ value: "i31ref", mutable: true }, 7);
            const gRoundTrip = new WebAssembly.Global(gI64.type(), 12n);

            // Tag: custom + JSTag + round-trip
            const tagEmpty = new WebAssembly.Tag({ parameters: [] });
            const tagMixed = new WebAssembly.Tag({ parameters: ["i32", "i64", "f32", "f64", "funcref", "externref"] });
            const tagRoundTrip = new WebAssembly.Tag(tagMixed.type());

            [
                // Memory checks
                tMemBefore.minimum === 2 && tMemBefore.maximum === 5 && tMemBefore.shared === false && tMemBefore.address === "i32",
                tMemAfter.minimum === 3 && tMemAfter.maximum === 5 && tMemAfter.shared === false && tMemAfter.address === "i32",
                !("maximum" in memUnbounded.type()) && memUnbounded.type().minimum === 1,
                memRoundTrip.type().minimum === 3 && memRoundTrip.type().maximum === 5,
                tMem64.minimum === 1n && tMem64.maximum === 4n && tMem64.shared === false && tMem64.address === "i64",
                expectTypeError(() => new WebAssembly.Memory({ initial: 1, minimum: 1 })),
                expectTypeError(() => new WebAssembly.Memory({})),
                expectTypeError(() => WebAssembly.Memory.prototype.type.call({})),
                WebAssembly.Memory.prototype.type.length === 0,

                // Table checks
                tTblBefore.element === "funcref" && tTblBefore.minimum === 2 && tTblBefore.maximum === 6 && tTblBefore.address === "i32",
                tTblAfter.element === "funcref" && tTblAfter.minimum === 4 && tTblAfter.maximum === 6 && tTblAfter.address === "i32",
                tblRoundTrip.length === 4 && tblRoundTrip.type().maximum === 6,
                tTblExt.element === "externref" && tTblExt.minimum === 1 && !("maximum" in tTblExt),
                tTbl64.element === "funcref" && tTbl64.minimum === 1n && tTbl64.maximum === 3n && tTbl64.address === "i64",
                expectTypeError(() => new WebAssembly.Table({ element: "funcref", initial: 1, minimum: 1 })),
                expectTypeError(() => WebAssembly.Table.prototype.type.call({})),
                WebAssembly.Table.prototype.type.length === 0,

                // Global checks
                JSON.stringify(gI32.type()) === JSON.stringify({ value: "i32", mutable: false }),
                JSON.stringify(gI64.type()) === JSON.stringify({ value: "i64", mutable: true }),
                JSON.stringify(gFunc.type()) === JSON.stringify({ value: "funcref", mutable: true }),
                JSON.stringify(gExt.type()) === JSON.stringify({ value: "externref", mutable: false }),
                JSON.stringify(gAnyDefault.type()) === JSON.stringify({ value: "anyref", mutable: true }),
                gAnyDefault.value === 5,
                JSON.stringify(gAnyInit.type()) === JSON.stringify({ value: "anyref", mutable: true }),
                JSON.stringify(gI31.type()) === JSON.stringify({ value: "i31ref", mutable: true }),
                gI31.value === 7,
                expectTypeError(() => new WebAssembly.Global({ value: "i31ref" }, {})),
                expectTypeError(() => { gI31.value = {}; }),
                gRoundTrip.value === 12n && gRoundTrip.type().mutable === true,
                expectTypeError(() => WebAssembly.Global.prototype.type.call({})),
                WebAssembly.Global.prototype.type.length === 0,

                // Tag checks
                JSON.stringify(tagEmpty.type()) === JSON.stringify({ parameters: [] }),
                JSON.stringify(tagMixed.type()) === JSON.stringify({ parameters: ["i32", "i64", "f32", "f64", "funcref", "externref"] }),
                JSON.stringify(tagRoundTrip.type()) === JSON.stringify(tagMixed.type()),
                JSON.stringify(WebAssembly.JSTag.type()) === JSON.stringify({ parameters: ["externref"] }),
                expectTypeError(() => WebAssembly.Tag.prototype.type.call({})),
                WebAssembly.Tag.prototype.type.length === 0,
            ].every(Boolean);
            """
        )
        #expect(result.isTruthy)
    }
}
