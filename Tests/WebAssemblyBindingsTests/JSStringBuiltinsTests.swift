import Foundation
import JavaScript
import Testing
import WebAssemblyBindings

struct JSStringBuiltinsTests {
    private func makeHost(
        consumeResponse: @escaping WebAssemblyHost.ConsumeResponse = { _, _, _ in }
    ) -> (JSContext, WebAssemblyHost) {
        let context = JSContext()
        let host = WebAssemblyHost(context: context, consumeResponse: consumeResponse)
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

    // Valtype encodings:
    //   i32 = [0x7f]
    //   externref = [0x6f]
    //   (ref extern) = [0x64, 0x6f]
    //   (ref null $t) = [0x63, t]
    //   (ref $t) = [0x64, t]
    private static let i32Type: [UInt8] = [0x7f]
    private static let externRef: [UInt8] = [0x6f]
    private static let refExtern: [UInt8] = [0x64, 0x6f]

    private static func refNull(_ typeIndex: Int) -> [UInt8] {
        [0x63] + leb128(typeIndex)
    }

    private static func funcType(_ params: [[UInt8]], _ results: [[UInt8]]) -> [UInt8] {
        [0x60] + vec(params) + vec(results)
    }

    private static func mutI16ArrayType() -> [UInt8] {
        // 0x5e (array), 0x77 (i16), 0x01 (mutable)
        [0x5e, 0x77, 0x01]
    }

    private static func immutI16ArrayType() -> [UInt8] {
        // 0x5e (array), 0x77 (i16), 0x00 (immutable)
        [0x5e, 0x77, 0x00]
    }

    private static func mutI8ArrayType() -> [UInt8] {
        // 0x5e (array), 0x78 (i8), 0x01 (mutable)
        [0x5e, 0x78, 0x01]
    }

    private static func importFunc(_ module: String, _ field: String, typeIndex: Int) -> [UInt8] {
        name(module) + name(field) + [0x00] + leb128(typeIndex)
    }

    private static func importGlobal(
        _ module: String,
        _ field: String,
        valType: [UInt8],
        mutable: Bool
    ) -> [UInt8] {
        name(module) + name(field) + [0x03] + valType + [mutable ? 0x01 : 0x00]
    }

    private static func exportItem(_ field: String, kind: UInt8, index: Int) -> [UInt8] {
        name(field) + [kind] + leb128(index)
    }

    /// Module importing and re-exporting all 13 `wasm:js-string` builtins plus helper
    /// functions to construct/read `(array (mut i16))` GC arrays for array builtins.
    private static func allBuiltinsModuleBytes() -> [UInt8] {
        // Types:
        //   0: (array (mut i16))
        //   1: (externref) -> ((ref extern))            [cast]
        //   2: (externref) -> (i32)                     [test, length]
        //   3: ((ref null 0), i32, i32) -> ((ref extern)) [fromCharCodeArray]
        //   4: (externref, (ref null 0), i32) -> (i32)  [intoCharCodeArray]
        //   5: (i32) -> ((ref extern))                  [fromCharCode, fromCodePoint]
        //   6: (externref, i32) -> (i32)                [charCodeAt, codePointAt]
        //   7: (externref, externref) -> ((ref extern)) [concat]
        //   8: (externref, i32, i32) -> ((ref extern))  [substring]
        //   9: (externref, externref) -> (i32)          [equals, compare]
        //  10: (i32, i32, i32) -> ((ref null 0))        [makeArray3]
        //  11: (i32) -> ((ref null 0))                  [makeZeroArray]
        //  12: ((ref null 0), i32) -> (i32)             [getElem]
        let types: [[UInt8]] = [
            mutI16ArrayType(),
            funcType([externRef], [refExtern]),
            funcType([externRef], [i32Type]),
            funcType([refNull(0), i32Type, i32Type], [refExtern]),
            funcType([externRef, refNull(0), i32Type], [i32Type]),
            funcType([i32Type], [refExtern]),
            funcType([externRef, i32Type], [i32Type]),
            funcType([externRef, externRef], [refExtern]),
            funcType([externRef, i32Type, i32Type], [refExtern]),
            funcType([externRef, externRef], [i32Type]),
            funcType([i32Type, i32Type, i32Type], [refNull(0)]),
            funcType([i32Type], [refNull(0)]),
            funcType([refNull(0), i32Type], [i32Type]),
        ]
        // Imported functions 0..12
        let imports: [[UInt8]] = [
            importFunc("wasm:js-string", "cast", typeIndex: 1),
            importFunc("wasm:js-string", "test", typeIndex: 2),
            importFunc("wasm:js-string", "fromCharCodeArray", typeIndex: 3),
            importFunc("wasm:js-string", "intoCharCodeArray", typeIndex: 4),
            importFunc("wasm:js-string", "fromCharCode", typeIndex: 5),
            importFunc("wasm:js-string", "fromCodePoint", typeIndex: 5),
            importFunc("wasm:js-string", "charCodeAt", typeIndex: 6),
            importFunc("wasm:js-string", "codePointAt", typeIndex: 6),
            importFunc("wasm:js-string", "length", typeIndex: 2),
            importFunc("wasm:js-string", "concat", typeIndex: 7),
            importFunc("wasm:js-string", "substring", typeIndex: 8),
            importFunc("wasm:js-string", "equals", typeIndex: 9),
            importFunc("wasm:js-string", "compare", typeIndex: 9),
        ]
        // Defined functions:
        //  13: makeArray3(a, b, c) -> array.new_fixed 0 3
        //  14: makeZeroArray(len) -> array.new_default 0
        //  15: getElem(arr, idx) -> array.get_u 0
        //  16: callFromArray(a, b, c, start, end) -> fromCharCodeArray(array.new_fixed(a,b,c), start, end)
        let extraTypes: [[UInt8]] = [
            funcType([i32Type, i32Type, i32Type, i32Type, i32Type], [refExtern])
        ]
        let exports: [[UInt8]] = [
            exportItem("cast", kind: 0, index: 0),
            exportItem("test", kind: 0, index: 1),
            exportItem("fromCharCodeArray", kind: 0, index: 2),
            exportItem("intoCharCodeArray", kind: 0, index: 3),
            exportItem("fromCharCode", kind: 0, index: 4),
            exportItem("fromCodePoint", kind: 0, index: 5),
            exportItem("charCodeAt", kind: 0, index: 6),
            exportItem("codePointAt", kind: 0, index: 7),
            exportItem("length", kind: 0, index: 8),
            exportItem("concat", kind: 0, index: 9),
            exportItem("substring", kind: 0, index: 10),
            exportItem("equals", kind: 0, index: 11),
            exportItem("compare", kind: 0, index: 12),
            exportItem("makeArray3", kind: 0, index: 13),
            exportItem("makeZeroArray", kind: 0, index: 14),
            exportItem("getElem", kind: 0, index: 15),
            exportItem("callFromArray", kind: 0, index: 16),
        ]
        let bodies: [[UInt8]] = [
            // makeArray3: local.get 0, local.get 1, local.get 2, array.new_fixed 0 3
            funcBody([0], [0x20, 0, 0x20, 1, 0x20, 2, 0xfb, 0x08, 0, 3]),
            // makeZeroArray: local.get 0, array.new_default 0
            funcBody([0], [0x20, 0, 0xfb, 0x07, 0]),
            // getElem: local.get 0, local.get 1, array.get_u 0
            funcBody([0], [0x20, 0, 0x20, 1, 0xfb, 0x0d, 0]),
            // callFromArray: local.get 0, 1, 2, array.new_fixed 0 3, local.get 3, local.get 4, call 2
            funcBody([0], [0x20, 0, 0x20, 1, 0x20, 2, 0xfb, 0x08, 0, 3, 0x20, 3, 0x20, 4, 0x10, 2]),
        ]
        return wasmModule([
            section(1, vec(types + extraTypes)),
            section(2, vec(imports)),
            section(3, [4, 10, 11, 12, 13]),
            section(7, vec(exports)),
            section(10, vec(bodies)),
        ])
    }

    @Test("All 13 wasm:js-string builtins execute with spec semantics and trap behavior")
    func allBuiltinsBehavior() throws {
        let (context, host) = makeHost()
        defer { withExtendedLifetime(host) {} }

        context.setGlobal("bytes", value: try context.makeArrayBuffer(copying: Self.allBuiltinsModuleBytes()))

        let result = try context.evaluate(
            """
            const mod = new WebAssembly.Module(bytes, { builtins: ["js-string"] });
            const importsList = WebAssembly.Module.imports(mod);
            const { exports } = new WebAssembly.Instance(mod);

            function traps(fn) {
                try {
                    fn();
                    return false;
                } catch (e) {
                    return e instanceof WebAssembly.RuntimeError;
                }
            }

            const arr = exports.makeArray3(0x41, 0xD83D, 0xDE00);
            const target = exports.makeZeroArray(6);
            const written = exports.intoCharCodeArray("A\\u{1F600}", target, 1);

            const loneHigh = exports.fromCharCode(0xD800);
            const loneLow = exports.fromCharCode(0xDC00);
            const combined = exports.concat(loneHigh, loneLow);
            const astral = exports.fromCodePoint(0x1F600);

            [
                // Builtins are excluded from Module.imports
                importsList.length === 0,

                // cast
                exports.cast("hello") === "hello",
                exports.cast("") === "",
                traps(() => exports.cast(null)),
                traps(() => exports.cast(undefined)),
                traps(() => exports.cast(42)),
                traps(() => exports.cast(new String("boxed"))),
                traps(() => exports.cast({})),

                // test
                exports.test("hello") === 1,
                exports.test("") === 1,
                exports.test(null) === 0,
                exports.test(undefined) === 0,
                exports.test(42) === 0,
                exports.test(new String("boxed")) === 0,
                exports.test({}) === 0,

                // fromCharCodeArray (via both Wasm call and exported JS call)
                exports.callFromArray(65, 66, 67, 0, 3) === "ABC",
                exports.callFromArray(65, 66, 67, 1, 2) === "B",
                exports.callFromArray(65, 66, 67, 3, 3) === "",
                exports.fromCharCodeArray(arr, 0, 3) === "A\\u{1F600}",
                exports.fromCharCodeArray(arr, 1, 3) === "\\u{1F600}",
                traps(() => exports.fromCharCodeArray(null, 0, 0)),
                traps(() => exports.fromCharCodeArray(arr, 2, 1)),
                traps(() => exports.fromCharCodeArray(arr, 0, 4)),
                traps(() => exports.fromCharCodeArray(arr, -1, 1)),

                // intoCharCodeArray
                written === 3,
                exports.getElem(target, 0) === 0,
                exports.getElem(target, 1) === 0x41,
                exports.getElem(target, 2) === 0xD83D,
                exports.getElem(target, 3) === 0xDE00,
                exports.getElem(target, 4) === 0,
                exports.intoCharCodeArray("", target, 6) === 0,
                traps(() => exports.intoCharCodeArray("", target, 7)),
                traps(() => exports.intoCharCodeArray("abcd", target, 3)),
                traps(() => exports.intoCharCodeArray("a", null, 0)),
                traps(() => exports.intoCharCodeArray(null, target, 0)),
                traps(() => exports.intoCharCodeArray(123, target, 0)),

                // fromCharCode
                exports.fromCharCode(65) === "A",
                exports.fromCharCode(0x10042) === "B",
                exports.fromCharCode(-1) === "\\uFFFF",

                // fromCodePoint
                exports.fromCodePoint(65) === "A",
                astral === "\\u{1F600}",
                exports.fromCodePoint(0xD800) === "\\uD800",
                exports.fromCodePoint(0x10FFFF).length === 2,
                traps(() => exports.fromCodePoint(0x110000)),
                traps(() => exports.fromCodePoint(-1)),

                // charCodeAt
                exports.charCodeAt("A\\u{1F600}", 0) === 0x41,
                exports.charCodeAt("A\\u{1F600}", 1) === 0xD83D,
                exports.charCodeAt("A\\u{1F600}", 2) === 0xDE00,
                traps(() => exports.charCodeAt("hi", 2)),
                traps(() => exports.charCodeAt("hi", -1)),
                traps(() => exports.charCodeAt(null, 0)),

                // codePointAt
                exports.codePointAt("A\\u{1F600}", 0) === 0x41,
                exports.codePointAt("A\\u{1F600}", 1) === 0x1F600,
                exports.codePointAt("A\\u{1F600}", 2) === 0xDE00,
                exports.codePointAt(loneHigh, 0) === 0xD800,
                traps(() => exports.codePointAt("hi", 2)),
                traps(() => exports.codePointAt("hi", -1)),
                traps(() => exports.codePointAt(null, 0)),

                // length
                exports.length("") === 0,
                exports.length("hello") === 5,
                exports.length("\\u{1F600}") === 2,
                traps(() => exports.length(null)),
                traps(() => exports.length(42)),

                // concat
                exports.concat("foo", "bar") === "foobar",
                combined.length === 2 && exports.codePointAt(combined, 0) === 0x10000,
                traps(() => exports.concat("a", null)),
                traps(() => exports.concat(null, "b")),

                // substring (unsigned indices, no swapping when start > end)
                exports.substring("abcdef", 1, 4) === "bcd",
                exports.substring("abcdef", 4, 1) === "",
                exports.substring("abcdef", 2, 100) === "cdef",
                exports.substring("abcdef", 10, 20) === "",
                exports.substring("abcdef", -1, 3) === "",
                exports.substring("abcdef", 2, -1) === "cdef",
                traps(() => exports.substring(null, 0, 1)),

                // equals (allows null, traps on non-null non-strings)
                exports.equals("abc", "abc") === 1,
                exports.equals("abc", "abd") === 0,
                exports.equals(null, null) === 1,
                exports.equals(null, "abc") === 0,
                exports.equals("abc", null) === 0,
                traps(() => exports.equals(undefined, null)),
                traps(() => exports.equals("1", 1)),
                traps(() => exports.equals(null, {})),

                // compare (UTF-16 code unit lexicographical order, traps on null)
                exports.compare("abc", "abc") === 0,
                exports.compare("abc", "abd") === -1,
                exports.compare("abd", "abc") === 1,
                exports.compare("ab", "abc") === -1,
                exports.compare("\\uD800", "\\uE000") === -1,
                traps(() => exports.compare(null, "a")),
                traps(() => exports.compare("a", null)),
                traps(() => exports.compare(1, 2)),
            ].every(Boolean);
            """
        )
        #expect(result.isTruthy)
    }

    @Test("importedStringConstants binds immutable (ref extern) globals and omits them from Module.imports")
    func importedStringConstants() throws {
        let (context, host) = makeHost()
        defer { withExtendedLifetime(host) {} }

        let bytes = Self.wasmModule([
            Self.section(1, Self.vec([Self.funcType([], [Self.refExtern])])),
            Self.section(
                2,
                Self.vec([
                    Self.importGlobal("str", "hello world", valType: Self.refExtern, mutable: false),
                    Self.importGlobal("str", "", valType: Self.refExtern, mutable: false),
                    Self.importGlobal("str", "😀", valType: Self.refExtern, mutable: false),
                    Self.importGlobal("env", "extra", valType: Self.i32Type, mutable: false),
                ])
            ),
            Self.section(3, [1, 0]),
            // Defined global initialized from imported string constant via global.get 0
            Self.section(6, Self.vec([Self.refExtern + [0x00, 0x23, 0x00, 0x0b]])),
            Self.section(
                7,
                Self.vec([
                    Self.exportItem("greeting", kind: 0x03, index: 0),
                    Self.exportItem("empty", kind: 0x03, index: 1),
                    Self.exportItem("emoji", kind: 0x03, index: 2),
                    Self.exportItem("copied", kind: 0x03, index: 4),
                    Self.exportItem("getGreeting", kind: 0x00, index: 0),
                ])
            ),
            Self.section(10, Self.vec([Self.funcBody([0], [0x23, 0x00])])),
        ])
        let emptyNamespaceBytes = Self.wasmModule([
            Self.section(
                2,
                Self.vec([
                    Self.importGlobal("", "compact", valType: Self.refExtern, mutable: false)
                ])
            ),
            Self.section(7, Self.vec([Self.exportItem("s", kind: 0x03, index: 0)])),
        ])
        context.setGlobal("bytes", value: try context.makeArrayBuffer(copying: bytes))
        context.setGlobal(
            "emptyNamespaceBytes",
            value: try context.makeArrayBuffer(copying: emptyNamespaceBytes)
        )

        let result = try context.evaluate(
            """
            const mod = new WebAssembly.Module(bytes, { importedStringConstants: "str" });
            const imports = WebAssembly.Module.imports(mod);
            let strNamespaceTouched = false;
            const importObject = {
                env: { extra: 9 },
                get str() {
                    strNamespaceTouched = true;
                    throw new Error("should not read importedStringConstants namespace");
                },
            };
            const inst = new WebAssembly.Instance(mod, importObject);

            const emptyNsMod = new WebAssembly.Module(
                emptyNamespaceBytes,
                { importedStringConstants: "" }
            );
            const emptyNsInst = new WebAssembly.Instance(emptyNsMod);

            [
                imports.length === 1,
                imports[0].module === "env" && imports[0].name === "extra" && imports[0].kind === "global",
                strNamespaceTouched === false,
                inst.exports.greeting.value === "hello world",
                inst.exports.empty.value === "",
                inst.exports.emoji.value === "\\u{1F600}",
                inst.exports.copied.value === "hello world",
                inst.exports.getGreeting() === "hello world",
                WebAssembly.Module.imports(emptyNsMod).length === 0,
                emptyNsInst.exports.s.value === "compact",
            ].every(Boolean);
            """
        )
        #expect(result.isTruthy)
    }

    @Test("Compile-time validation rejects malformed builtin and string constant signatures")
    func compileTimeValidationAndFeatureDetection() throws {
        let (context, host) = makeHost()
        defer { withExtendedLifetime(host) {} }

        // Wrong signature for cast: (externref) -> (i32) instead of (ref extern)
        let wrongCastSig = Self.wasmModule([
            Self.section(1, Self.vec([Self.funcType([Self.externRef], [Self.i32Type])])),
            Self.section(2, Self.vec([Self.importFunc("wasm:js-string", "cast", typeIndex: 0)])),
        ])
        // Unknown builtin name
        let unknownBuiltin = Self.wasmModule([
            Self.section(1, Self.vec([Self.funcType([Self.externRef], [Self.i32Type])])),
            Self.section(2, Self.vec([Self.importFunc("wasm:js-string", "noSuchOp", typeIndex: 0)])),
        ])
        // Global imported from wasm:js-string (must be function)
        let globalInBuiltinNs = Self.wasmModule([
            Self.section(
                2,
                Self.vec([
                    Self.importGlobal("wasm:js-string", "cast", valType: Self.refExtern, mutable: false)
                ])
            )
        ])
        // Immutable i16 array passed to fromCharCodeArray (must be mutable i16)
        let immutableArraySig = Self.wasmModule([
            Self.section(
                1,
                Self.vec([
                    Self.immutI16ArrayType(),
                    Self.funcType([Self.refNull(0), Self.i32Type, Self.i32Type], [Self.refExtern]),
                ])
            ),
            Self.section(2, Self.vec([Self.importFunc("wasm:js-string", "fromCharCodeArray", typeIndex: 1)])),
        ])
        // Mutable i8 array passed to intoCharCodeArray (must be mutable i16)
        let i8ArraySig = Self.wasmModule([
            Self.section(
                1,
                Self.vec([
                    Self.mutI8ArrayType(),
                    Self.funcType([Self.externRef, Self.refNull(0), Self.i32Type], [Self.i32Type]),
                ])
            ),
            Self.section(2, Self.vec([Self.importFunc("wasm:js-string", "intoCharCodeArray", typeIndex: 1)])),
        ])
        // Nullable externref global for importedStringConstants (must be non-null (ref extern))
        let nullableConstant = Self.wasmModule([
            Self.section(
                2,
                Self.vec([Self.importGlobal("c", "hi", valType: Self.externRef, mutable: false)])
            )
        ])
        // Mutable (ref extern) global for importedStringConstants (must be immutable)
        let mutableConstant = Self.wasmModule([
            Self.section(
                2,
                Self.vec([Self.importGlobal("c", "hi", valType: Self.refExtern, mutable: true)])
            )
        ])
        // Function imported from importedStringConstants namespace (must be global)
        let functionConstant = Self.wasmModule([
            Self.section(1, Self.vec([Self.funcType([], [])])),
            Self.section(2, Self.vec([Self.importFunc("c", "hi", typeIndex: 0)])),
        ])
        // Valid minimal builtin module
        let validBuiltin = Self.wasmModule([
            Self.section(1, Self.vec([Self.funcType([Self.externRef], [Self.i32Type])])),
            Self.section(2, Self.vec([Self.importFunc("wasm:js-string", "length", typeIndex: 0)])),
            Self.section(7, Self.vec([Self.exportItem("len", kind: 0, index: 0)])),
        ])

        context.setGlobal("wrongCastSig", value: try context.makeArrayBuffer(copying: wrongCastSig))
        context.setGlobal("unknownBuiltin", value: try context.makeArrayBuffer(copying: unknownBuiltin))
        context.setGlobal("globalInBuiltinNs", value: try context.makeArrayBuffer(copying: globalInBuiltinNs))
        context.setGlobal("immutableArraySig", value: try context.makeArrayBuffer(copying: immutableArraySig))
        context.setGlobal("i8ArraySig", value: try context.makeArrayBuffer(copying: i8ArraySig))
        context.setGlobal("nullableConstant", value: try context.makeArrayBuffer(copying: nullableConstant))
        context.setGlobal("mutableConstant", value: try context.makeArrayBuffer(copying: mutableConstant))
        context.setGlobal("functionConstant", value: try context.makeArrayBuffer(copying: functionConstant))
        context.setGlobal("validBuiltin", value: try context.makeArrayBuffer(copying: validBuiltin))

        let result = try context.evaluate(
            """
            function throws(ctor, fn) {
                try {
                    fn();
                    return false;
                } catch (e) {
                    return e instanceof ctor;
                }
            }

            const opts = { builtins: ["js-string"] };
            const constOpts = { importedStringConstants: "c" };

            [
                // Without builtins option, wrongCastSig is a plain valid Wasm module
                WebAssembly.validate(wrongCastSig) === true,
                // With builtins: ["js-string"], feature detection rejects invalid signatures
                WebAssembly.validate(wrongCastSig, opts) === false,
                WebAssembly.validate(unknownBuiltin, opts) === false,
                WebAssembly.validate(globalInBuiltinNs, opts) === false,
                WebAssembly.validate(immutableArraySig, opts) === false,
                WebAssembly.validate(i8ArraySig, opts) === false,
                WebAssembly.validate(validBuiltin, opts) === true,
                // Unknown builtins in list are ignored
                WebAssembly.validate(validBuiltin, { builtins: ["future-builtin", "js-string"] }) === true,
                WebAssembly.validate(wrongCastSig, { builtins: ["future-builtin"] }) === true,
                // String constant validation
                WebAssembly.validate(nullableConstant, constOpts) === false,
                WebAssembly.validate(mutableConstant, constOpts) === false,
                WebAssembly.validate(functionConstant, constOpts) === false,
                // Namespace collision between builtins and importedStringConstants
                WebAssembly.validate(validBuiltin, {
                    builtins: ["js-string"],
                    importedStringConstants: "wasm:js-string",
                }) === false,
                // Module constructor throws CompileError on invalid signatures
                throws(WebAssembly.CompileError, () => new WebAssembly.Module(wrongCastSig, opts)),
                throws(WebAssembly.CompileError, () => new WebAssembly.Module(nullableConstant, constOpts)),
                // Invalid compileOptions throw TypeError (including in validate)
                throws(TypeError, () => WebAssembly.validate(validBuiltin, 42)),
                throws(TypeError, () => WebAssembly.validate(validBuiltin, { builtins: 42 })),
                throws(TypeError, () => new WebAssembly.Module(validBuiltin, "bad")),
            ].every(Boolean);
            """
        )
        #expect(result.isTruthy)
    }

    @Test("compile, instantiate, compileStreaming, and instantiateStreaming accept compileOptions")
    func asyncAndStreamingCompileOptions() throws {
        let bytes = Self.wasmModule([
            Self.section(
                1,
                Self.vec([
                    Self.funcType([Self.externRef, Self.externRef], [Self.refExtern]),
                    Self.funcType([], [Self.refExtern]),
                ])
            ),
            Self.section(
                2,
                Self.vec([
                    Self.importFunc("wasm:js-string", "concat", typeIndex: 0),
                    Self.importGlobal("s", "hello ", valType: Self.refExtern, mutable: false),
                    Self.importGlobal("s", "wasm", valType: Self.refExtern, mutable: false),
                ])
            ),
            Self.section(3, [1, 1]),
            Self.section(7, Self.vec([Self.exportItem("greet", kind: 0, index: 1)])),
            Self.section(10, Self.vec([Self.funcBody([0], [0x23, 0x00, 0x23, 0x01, 0x10, 0x00])])),
        ])
        let badBytes = Self.wasmModule([
            Self.section(1, Self.vec([Self.funcType([Self.externRef], [Self.i32Type])])),
            Self.section(2, Self.vec([Self.importFunc("wasm:js-string", "cast", typeIndex: 0)])),
        ])

        let (context, host) = makeHost { response, compilation, finish in
            let payload: [UInt8]
            if case .string(let label) = response, label == "bad" {
                payload = badBytes
            } else {
                payload = bytes
            }
            compilation.append(Data(payload))
            try finish(.success(Data()))
        }
        defer { withExtendedLifetime(host) {} }

        context.setGlobal("bytes", value: try context.makeArrayBuffer(copying: bytes))
        context.setGlobal("badBytes", value: try context.makeArrayBuffer(copying: badBytes))

        try context.evaluate(
            """
            const opts = { builtins: ["js-string"], importedStringConstants: "s" };
            globalThis.results = {};
            WebAssembly.compile(bytes, opts).then(mod => {
                const inst = new WebAssembly.Instance(mod);
                globalThis.results.compile = inst.exports.greet();
            });
            WebAssembly.instantiate(bytes, undefined, opts).then(({ instance }) => {
                globalThis.results.instantiate = instance.exports.greet();
            });
            WebAssembly.compileStreaming(Promise.resolve("good"), opts).then(mod => {
                const inst = new WebAssembly.Instance(mod);
                globalThis.results.compileStreaming = inst.exports.greet();
            });
            WebAssembly.instantiateStreaming(Promise.resolve("good"), undefined, opts).then(({ instance }) => {
                globalThis.results.instantiateStreaming = instance.exports.greet();
            });
            WebAssembly.compile(badBytes, opts).catch(e => {
                globalThis.results.compileRejected = e instanceof WebAssembly.CompileError;
            });
            WebAssembly.compileStreaming(Promise.resolve("bad"), opts).catch(e => {
                globalThis.results.streamingRejected = e instanceof WebAssembly.CompileError;
            });
            WebAssembly.instantiateStreaming(Promise.resolve("good"), undefined, { builtins: 99 }).catch(e => {
                globalThis.results.badOptsRejected = e instanceof TypeError;
            });
            """
        )
        _ = try context.performMicrotaskCheckpoint()

        let passed = try context.evaluate(
            """
            [
                globalThis.results.compile === "hello wasm",
                globalThis.results.instantiate === "hello wasm",
                globalThis.results.compileStreaming === "hello wasm",
                globalThis.results.instantiateStreaming === "hello wasm",
                globalThis.results.compileRejected === true,
                globalThis.results.streamingRejected === true,
                globalThis.results.badOptsRejected === true,
            ].every(Boolean);
            """
        )
        #expect(passed.isTruthy)
    }
}
