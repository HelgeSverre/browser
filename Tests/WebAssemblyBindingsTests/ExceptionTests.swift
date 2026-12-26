import JavaScript
import Testing
import WebAssemblyBindings

struct ExceptionTests {
    private func makeHost(fuel: Int? = nil) -> (JSContext, WebAssemblyHost) {
        let context = JSContext()
        let host = WebAssemblyHost(context: context, fuel: fuel) { _, _, _ in }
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

    @Test("WebAssembly.Exception constructs, checks tag identity, reads args, and captures optional stack")
    func constructAndInspect() throws {
        let (context, host) = makeHost()
        defer { withExtendedLifetime(host) {} }

        let fnModuleBytes = Self.wasmModule([
            Self.section(1, Self.vec([[0x60, 0, 1, 0x7f]])),
            Self.section(3, [1, 0]),
            Self.section(7, Self.vec([Self.name("f") + [0, 0]])),
            Self.section(10, Self.vec([Self.funcBody([0], [0x41, 7])])),
        ])
        context.setGlobal("fnModuleBytes", value: try context.makeArrayBuffer(copying: fnModuleBytes))

        let result = try context.evaluate(
            """
            const fn = new WebAssembly.Instance(new WebAssembly.Module(fnModuleBytes)).exports.f;
            const tag = new WebAssembly.Tag({
                parameters: ["i32", "i64", "f32", "f64", "externref", "funcref"]
            });
            const sameShapeOtherTag = new WebAssembly.Tag({
                parameters: ["i32", "i64", "f32", "f64", "externref", "funcref"]
            });
            const sentinel = { ok: true };
            const exn = new WebAssembly.Exception(tag, [-5, 9007199254740993n, 1.5, 2.25, sentinel, fn]);
            const emptyTag = new WebAssembly.Tag({ parameters: [] });
            const emptyExn = new WebAssembly.Exception(emptyTag, [], null);
            const traced = new WebAssembly.Exception(emptyTag, [], { traceStack: true });
            const untraced = new WebAssembly.Exception(emptyTag, [], { traceStack: false });

            function expectError(ctor, run) {
                try {
                    run();
                    return false;
                } catch (e) {
                    return e instanceof ctor;
                }
            }

            const v128Tag = new WebAssembly.Tag({ parameters: ["v128"] });

            [
                exn instanceof WebAssembly.Exception,
                Object.prototype.toString.call(exn) === "[object WebAssembly.Exception]",
                WebAssembly.Exception.length === 2,
                exn.is(tag) === true,
                exn.is(sameShapeOtherTag) === false,
                exn.is(emptyTag) === false,
                exn.getArg(tag, 0) === -5,
                exn.getArg(tag, 1) === 9007199254740993n,
                exn.getArg(tag, 2) === 1.5,
                exn.getArg(tag, 3) === 2.25,
                exn.getArg(tag, 4) === sentinel,
                exn.getArg(tag, 5) === fn,
                emptyExn.is(emptyTag) === true,
                exn.stack === undefined,
                untraced.stack === undefined,
                typeof traced.stack === "string" && traced.stack.length > 0,
                expectError(TypeError, () => WebAssembly.Exception(emptyTag, [])),
                expectError(TypeError, () => new WebAssembly.Exception({}, [])),
                expectError(TypeError, () => new WebAssembly.Exception(emptyTag)),
                expectError(TypeError, () => new WebAssembly.Exception(emptyTag, 123)),
                expectError(TypeError, () => new WebAssembly.Exception(emptyTag, [1])),
                expectError(TypeError, () => new WebAssembly.Exception(tag, [1])),
                expectError(TypeError, () => new WebAssembly.Exception(emptyTag, [], 42)),
                expectError(TypeError, () => new WebAssembly.Exception(v128Tag, [0])),
                expectError(TypeError, () => exn.is({})),
                expectError(TypeError, () => WebAssembly.Exception.prototype.is.call({}, tag)),
                expectError(TypeError, () => exn.getArg(sameShapeOtherTag, 0)),
                expectError(TypeError, () => exn.getArg({}, 0)),
                expectError(TypeError, () => exn.getArg(tag, -1)),
                expectError(TypeError, () => exn.getArg(tag, NaN)),
                expectError(TypeError, () => exn.getArg(tag, 4294967296)),
                expectError(RangeError, () => exn.getArg(tag, 6)),
                expectError(RangeError, () => emptyExn.getArg(emptyTag, 0)),
            ].every(Boolean);
            """
        )
        #expect(result.isTruthy)
    }

    @Test("WebAssembly.JSTag is a single externref Tag with stable identity across imports and exports")
    func jsTagIdentityAndValidation() throws {
        let (context, host) = makeHost()
        defer { withExtendedLifetime(host) {} }

        let validBytes = Self.wasmModule([
            Self.section(1, Self.vec([[0x60, 1, 0x6f, 0]])),
            Self.section(2, Self.vec([Self.name("e") + Self.name("jsTag") + [4, 0, 0]])),
            Self.section(7, Self.vec([Self.name("tag") + [4, 0]])),
        ])
        let wrongSigBytes = Self.wasmModule([
            Self.section(1, Self.vec([[0x60, 1, 0x7f, 0]])),
            Self.section(2, Self.vec([Self.name("e") + Self.name("jsTag") + [4, 0, 0]])),
        ])
        context.setGlobal("validBytes", value: try context.makeArrayBuffer(copying: validBytes))
        context.setGlobal("wrongSigBytes", value: try context.makeArrayBuffer(copying: wrongSigBytes))

        let result = try context.evaluate(
            """
            const inst = new WebAssembly.Instance(
                new WebAssembly.Module(validBytes),
                { e: { jsTag: WebAssembly.JSTag } }
            );
            const payload = { kind: "wrapped" };
            const manual = new WebAssembly.Exception(WebAssembly.JSTag, [payload]);
            let linkFailed = false;
            try {
                new WebAssembly.Instance(
                    new WebAssembly.Module(wrongSigBytes),
                    { e: { jsTag: WebAssembly.JSTag } }
                );
            } catch (e) {
                linkFailed = e instanceof WebAssembly.LinkError;
            }
            [
                WebAssembly.JSTag instanceof WebAssembly.Tag,
                inst.exports.tag === WebAssembly.JSTag,
                manual.is(WebAssembly.JSTag) === true,
                manual.getArg(WebAssembly.JSTag, 0) === payload,
                linkFailed,
            ].every(Boolean);
            """
        )
        #expect(result.isTruthy)
    }

    @Test(
        "Wasm throws custom and JSTag exceptions to JS and handles JS-thrown exceptions across the boundary"
    )
    func roundTripAcrossJSAndWasm() throws {
        let (context, host) = makeHost()
        defer { withExtendedLifetime(host) {} }

        // Types:
        //   0: (i32) -> ()          [tag $t_i32, throwTag]
        //   1: (externref) -> ()    [tag $jsTag, throwJS]
        //   2: () -> ()             [import $cb, throwLocal, passThrough, catchAndRethrow, trap]
        //   3: () -> (i32)          [catchTag]
        //   4: () -> (externref)    [catchJS]
        //   5: (i32, i64) -> ()     [defined tag $localTag]
        let bytes = Self.wasmModule([
            Self.section(
                1,
                Self.vec([
                    [0x60, 1, 0x7f, 0],
                    [0x60, 1, 0x6f, 0],
                    [0x60, 0, 0],
                    [0x60, 0, 1, 0x7f],
                    [0x60, 0, 1, 0x6f],
                    [0x60, 2, 0x7f, 0x7e, 0],
                ])
            ),
            Self.section(
                2,
                Self.vec([
                    Self.name("e") + Self.name("tag") + [4, 0, 0],
                    Self.name("e") + Self.name("jsTag") + [4, 0, 1],
                    Self.name("e") + Self.name("cb") + [0, 2],
                ])
            ),
            Self.section(3, [8, 0, 2, 1, 3, 4, 2, 2, 2]),
            Self.section(13, Self.vec([[0, 5]])),
            Self.section(
                7,
                Self.vec([
                    Self.name("throwTag") + [0, 1],
                    Self.name("throwLocal") + [0, 2],
                    Self.name("throwJS") + [0, 3],
                    Self.name("catchTag") + [0, 4],
                    Self.name("catchJS") + [0, 5],
                    Self.name("passThrough") + [0, 6],
                    Self.name("catchAndRethrow") + [0, 7],
                    Self.name("trap") + [0, 8],
                    Self.name("localTag") + [4, 2],
                ])
            ),
            Self.section(
                10,
                Self.vec([
                    // func 1: throwTag(x)
                    Self.funcBody([0], [0x20, 0, 0x08, 0]),
                    // func 2: throwLocal() -> throw 2 (42, 99)
                    Self.funcBody([0], [0x41, 42, 0x42, 0xe3, 0x00, 0x08, 2]),
                    // func 3: throwJS(x)
                    Self.funcBody([0], [0x20, 0, 0x08, 1]),
                    // func 4: catchTag() -> i32
                    Self.funcBody(
                        [0],
                        [
                            0x02, 0x7f,
                            0x1f, 0x40, 1, 0, 0, 0,
                            0x10, 0,
                            0x0b,
                            0x41, 0x7f,
                            0x0b,
                        ]
                    ),
                    // func 5: catchJS() -> externref
                    Self.funcBody(
                        [0],
                        [
                            0x02, 0x6f,
                            0x1f, 0x40, 1, 0, 1, 0,
                            0x10, 0,
                            0x0b,
                            0xd0, 0x6f,
                            0x0b,
                        ]
                    ),
                    // func 6: passThrough()
                    Self.funcBody([0], [0x10, 0]),
                    // func 7: catchAndRethrow()
                    Self.funcBody(
                        [0],
                        [
                            0x02, 0x69,
                            0x1f, 0x40, 1, 3, 0,
                            0x10, 0,
                            0x0b,
                            0x0f,
                            0x0b,
                            0x0a,
                        ]
                    ),
                    // func 8: trap()
                    Self.funcBody([0], [0x00]),
                ])
            ),
        ])
        context.setGlobal("bytes", value: try context.makeArrayBuffer(copying: bytes))

        let result = try context.evaluate(
            """
            const sharedTag = new WebAssembly.Tag({ parameters: ["i32"] });
            const unrelatedTag = new WebAssembly.Tag({ parameters: ["i32"] });
            let callback = () => {};
            const { exports } = new WebAssembly.Instance(
                new WebAssembly.Module(bytes),
                { e: { tag: sharedTag, jsTag: WebAssembly.JSTag, cb: () => callback() } }
            );

            // 1. Wasm throws imported tag -> JS catches WebAssembly.Exception
            let caughtImported;
            try { exports.throwTag(123); } catch (e) { caughtImported = e; }

            // 2. Wasm throws defined tag -> JS catches and inspects via exported localTag
            let caughtLocal;
            try { exports.throwLocal(); } catch (e) { caughtLocal = e; }

            // 3. Wasm throws JSTag with JS values -> JS catches the unwrapped values directly
            const thrownObj = new Error("from wasm");
            let caughtObj, caughtNull, caughtUndef, caughtStr;
            try { exports.throwJS(thrownObj); } catch (e) { caughtObj = e; }
            try { exports.throwJS(null); } catch (e) { caughtNull = e; }
            try { exports.throwJS(undefined); } catch (e) { caughtUndef = e; }
            try { exports.throwJS("hello"); } catch (e) { caughtStr = e; }

            // 4. JS throws WebAssembly.Exception -> Wasm catches matching tag
            const jsCreated = new WebAssembly.Exception(sharedTag, [77]);
            callback = () => { throw jsCreated; };
            const caughtByWasmTag = exports.catchTag();

            // 5. JS throws WebAssembly.Exception -> uncaught or rethrown via throw_ref preserves identity
            let passedThroughExn, rethrownExn;
            try { exports.passThrough(); } catch (e) { passedThroughExn = e; }
            try { exports.catchAndRethrow(); } catch (e) { rethrownExn = e; }

            // 6. JS throws plain JS values -> Wasm catches via JSTag or rethrows preserving identity
            const jsErr = new TypeError("boom");
            callback = () => { throw jsErr; };
            const caughtByWasmJS = exports.catchJS();
            let rethrownJSErr;
            try { exports.catchAndRethrow(); } catch (e) { rethrownJSErr = e; }

            // 7. JS throws a WebAssembly.Exception constructed with JSTag -> identity preserved through Wasm
            const manualJSTagExn = new WebAssembly.Exception(WebAssembly.JSTag, [jsErr]);
            callback = () => { throw manualJSTagExn; };
            let passedManualJSTag;
            try { exports.passThrough(); } catch (e) { passedManualJSTag = e; }

            // 8. Nested Wasm -> JS -> Wasm: inner Wasm throws sharedTag, JS inspects & rethrows, outer Wasm catches
            callback = () => {
                try {
                    exports.throwTag(555);
                } catch (e) {
                    if (!e.is(sharedTag) || e.getArg(sharedTag, 0) !== 555) throw new Error("mismatch");
                    throw e;
                }
            };
            const nestedCaught = exports.catchTag();

            // 9. Inner Wasm trap crosses JS as WebAssembly.RuntimeError and can be caught by outer Wasm JSTag
            callback = () => { exports.trap(); };
            const caughtTrapAsJS = exports.catchJS();

            [
                caughtImported instanceof WebAssembly.Exception,
                caughtImported.is(sharedTag) === true,
                caughtImported.is(unrelatedTag) === false,
                caughtImported.getArg(sharedTag, 0) === 123,
                caughtLocal instanceof WebAssembly.Exception,
                caughtLocal.is(exports.localTag) === true,
                caughtLocal.getArg(exports.localTag, 0) === 42,
                caughtLocal.getArg(exports.localTag, 1) === 99n,
                caughtObj === thrownObj,
                caughtNull === null,
                caughtUndef === undefined,
                caughtStr === "hello",
                caughtByWasmTag === 77,
                passedThroughExn === jsCreated,
                rethrownExn === jsCreated,
                caughtByWasmJS === jsErr,
                rethrownJSErr === jsErr,
                passedManualJSTag === manualJSTagExn,
                nestedCaught === 555,
                caughtTrapAsJS instanceof WebAssembly.RuntimeError,
            ].every(Boolean);
            """
        )
        #expect(result.isTruthy)
    }

    @Test("Start function exceptions surface as JS exceptions and fuel exhaustion bypasses catch_all")
    func startFunctionAndFuelExhaustion() throws {
        let (context, host) = makeHost(fuel: 64)
        defer { withExtendedLifetime(host) {} }

        let startThrowBytes = Self.wasmModule([
            Self.section(1, Self.vec([[0x60, 1, 0x7f, 0], [0x60, 0, 0]])),
            Self.section(2, Self.vec([Self.name("e") + Self.name("t") + [4, 0, 0]])),
            Self.section(3, [1, 1]),
            Self.section(8, [0]),
            Self.section(10, Self.vec([Self.funcBody([0], [0x41, 7, 0x08, 0])])),
        ])
        let fuelBytes = Self.wasmModule([
            Self.section(1, Self.vec([[0x60, 0, 0]])),
            Self.section(2, Self.vec([Self.name("e") + Self.name("g") + [0, 0]])),
            Self.section(3, [1, 0]),
            Self.section(7, Self.vec([Self.name("f") + [0, 1]])),
            Self.section(
                10,
                Self.vec([
                    Self.funcBody(
                        [0],
                        [
                            0x02, 0x40,
                            0x1f, 0x40, 1, 2, 0,
                            0x10, 0,
                            0x0b,
                            0x0b,
                        ]
                    )
                ])
            ),
        ])
        context.setGlobal("startThrowBytes", value: try context.makeArrayBuffer(copying: startThrowBytes))
        context.setGlobal("fuelBytes", value: try context.makeArrayBuffer(copying: fuelBytes))

        let startOK = try context.evaluate(
            """
            const tag = new WebAssembly.Tag({ parameters: ["i32"] });
            let caught;
            try {
                new WebAssembly.Instance(new WebAssembly.Module(startThrowBytes), { e: { t: tag } });
            } catch (e) {
                caught = e;
            }
            caught instanceof WebAssembly.Exception && caught.is(tag) && caught.getArg(tag, 0) === 7;
            """
        )
        #expect(startOK.isTruthy)

        try context.evaluate(
            """
            const fuelMod = new WebAssembly.Module(fuelBytes);
            let f;
            const inst = new WebAssembly.Instance(fuelMod, { e: { g() { f(); } } });
            f = inst.exports.f;
            """
        )
        do {
            try context.evaluate("f()")
            Issue.record("catch_all swallowed fuel exhaustion")
        } catch JSError.budgetExceeded {}
    }
}
