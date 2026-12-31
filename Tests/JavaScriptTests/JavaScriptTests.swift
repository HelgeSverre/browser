import Dispatch
import Foundation
import Platform
import Synchronization
import Testing

@testable import JavaScript

@Suite("JavaScript interpreter")
struct JavaScriptTests {
    @Test("variables persist in a context and assignments return their value")
    func persistentGlobalScope() throws {
        let context = JSContext()
        #expect(try context.evaluate("let total = 4").description == "undefined")
        #expect(try context.evaluate("total += 6").description == "10")
        #expect(try context.evaluate("total").description == "10")
        #expect(
            try context.evaluate("globalThis.rate = 3; function read() { return rate; } read()").description
                == "3"
        )
        #expect(try context.evaluate("globalThis.rate = 4; read()").description == "4")
        #expect(try context.evaluate("let rate = 8; read()").description == "8")
    }

    @Test("host functions provide explicit synchronous browser bridges")
    func hostFunction() throws {
        let context = JSContext()
        var received: [String] = []
        context.setHostFunction("record") { values in
            received = values.map(\.description)
            return .number(Double(values.count))
        }
        #expect(try context.evaluate("record('title', 4)").description == "2")
        #expect(received == ["title", "4"])
    }

    @Test("host accessor hooks read and write native state synchronously")
    func hostAccessors() throws {
        let context = JSContext()
        let document = JSObject()
        var title = "Initial"
        document.defineAccessor(
            "title",
            getter: { .string(title) },
            setter: { value in title = value.description }
        )
        context.setGlobal("document", value: .object(document))
        #expect(try context.evaluate("document.title").description == "Initial")
        #expect(try context.evaluate("document.title = 'Updated'").description == "Updated")
        #expect(title == "Updated")
    }

    @Test func readOnlyHostIndicesCannotBeDeletedOrShadowed() throws {
        let context = JSContext()
        let host = JSObject()
        host.defineLiveProperties(
            indexed: true,
            keys: { ["0"] },
            value: { key in key == "0" ? .string("x") : nil }
        )
        context.setGlobal("host", value: .object(host))
        #expect(
            try context.evaluate(
                """
                const descriptor = Object.getOwnPropertyDescriptor(host, "0");
                const removed = Reflect.deleteProperty(host, "0");
                const replaced = Reflect.defineProperty(host, "0", {value: "y"});
                const added = Reflect.set(host, 1, "z");
                host.note = true;
                [descriptor.configurable, descriptor.enumerable, descriptor.writable,
                 removed, replaced, added, host[0], Reflect.deleteProperty(host, 1), host.note].join();
                """
            ).description == "true,true,false,false,false,false,x,true,true"
        )
    }

    @Test("a host accessor can report a native exception to JavaScript")
    func throwingHostAccessor() throws {
        let context = JSContext()
        let host = JSObject()
        host.defineThrowingAccessor("value") {
            throw JSHostException("SecurityError", "Access denied")
        }
        context.setGlobal("host", value: .object(host))

        #expect(
            try context.evaluate(
                """
                const descriptor = Object.getOwnPropertyDescriptor(host, "value");
                try { host.value } catch (error) { typeof descriptor.get + "/" + error.name }
                """
            ).description == "function/SecurityError"
        )
    }

    @Test("undefined identifiers and malformed programs report engine errors")
    func errors() throws {
        let context = JSContext()
        #expect(throws: JSError.self) { try context.evaluate("missingName") }
        #expect(throws: JSError.self) { try context.evaluate("var = 4;") }
        #expect(throws: JSError.self) { try context.evaluate("4()") }
    }

    @Test("step and recursion limits terminate untrusted programs")
    func budgets() throws {
        let interrupted = JSContext()
        let stop: @Sendable () -> Bool = { true }
        let proceed: @Sendable () -> Bool = { false }
        _ = interrupted.withInterruptionCheck(stop) {
            interrupted.withInterruptionCheck(proceed) {
                #expect(throws: JSError.budgetExceeded("execution interrupted")) {
                    try interrupted.evaluate("let n = 0; while (++n < 500) {}")
                }
            }
        }
        #expect(try interrupted.evaluate("1 + 1").description == "2")

        let limited = JSContext(limits: .init(maximumSteps: 100, maximumCallDepth: 8))
        let limit = JSError.budgetExceeded("maximumSteps reached")
        #expect(throws: limit) {
            try limited.evaluate("try { 3n ** 10338n } catch {}")
        }
        #expect(throws: limit) {
            try limited.evaluate("async function early() { while (true) {} } early()")
        }
        try limited.evaluate(
            """
            let caught = false;
            async function later() { await 0; while (true) {} }
            const result = later();
            """
        )
        let jobs = try limited.performMicrotaskCheckpoint()
        #expect(jobs.uncaughtErrors == [limit])
        try limited.evaluate("result.catch(() => { caught = true; })")
        try limited.performMicrotaskCheckpoint()
        #expect(try limited.evaluate("caught").description == "false")
        try limited.evaluate(
            """
            async function consume() {
                for (const item of "a" + "b".repeat(128)) {
                    if (item === "a") await item;
                }
            }
            consume().catch(() => { caught = true; });
            """
        )
        #expect(try limited.performMicrotaskCheckpoint().uncaughtErrors == [limit])
        #expect(try limited.evaluate("caught").description == "false")
        try interrupted.evaluate(
            """
            var caught = false;
            (async () => {
                try { for await (const item of "a".repeat(128)) {} }
                catch { caught = true; }
            })().catch(() => { caught = true; });
            """
        )
        let stopped = interrupted.withInterruptionCheck(stop) {
            Result { try interrupted.performMicrotaskCheckpoint() }
        }
        #expect(try stopped.get().uncaughtErrors == [.budgetExceeded("execution interrupted")])
        #expect(try interrupted.evaluate("caught").description == "false")
        #expect(throws: JSError.self) { try limited.evaluate("while (true) { }") }
        #expect(throws: JSError.range("maximumCallDepth reached")) {
            try limited.evaluate("function recurse() { return recurse(); } recurse()")
        }

        #expect(throws: JSError.range("maximumCallDepth reached")) {
            try limited.evaluate("function* nested() { yield* nested() } nested().next()")
        }

        let context = JSContext()
        let result = try context.evaluate(
            """
            function run(n) {
                for (let i = 0; i < 1; i++) { try { return run(n + 1); } finally {} }
            }
            try { run(0); } catch (error) { error.name; }
            """
        )
        #expect(result.description == "RangeError")
        #expect(try context.evaluate("3 + 4").description == "7")
    }

    @Test("large numeric literals, cyclic arrays, and sparse indexes remain safe")
    func safetyEdges() throws {
        let context = JSContext()
        #expect(try context.evaluate("1e308 + 1e308").description == "Infinity")
        #expect(try context.evaluate("9223372036854775808").description == "9223372036854776000")
        #expect(try context.evaluate("9223372036854775808n").inspectedDescription == "9223372036854775808n")
        #expect(
            try context.evaluate("let a = []; a[1000000000] = a; a[1000000000] === a").description
                == "true"
        )
        #expect(try context.evaluate("a").inspectedDescription == "[<1000000000 empty>, [Circular]]")
        #expect(
            try context.evaluate("let b = []; b['9223372036854775807'] = 1; b.length").description
                == "0"
        )
    }

    @Test("ArrayBuffer validates byte lengths, copies slices, and releases detached storage")
    func arrayBuffers() throws {
        let context = JSContext()
        #expect(try context.evaluate("new ArrayBuffer().byteLength").description == "0")
        #expect(try context.evaluate("new ArrayBuffer(3.9).byteLength").description == "3")
        #expect(
            try context.evaluate("Object.prototype.toString.call(new ArrayBuffer(1))").description
                == "[object ArrayBuffer]"
        )
        #expect(try context.evaluate("ArrayBuffer.isView(new ArrayBuffer(1))").description == "false")
        #expect(throws: JSError.self) { try context.evaluate("ArrayBuffer(1)") }
        #expect(throws: JSError.self) { try context.evaluate("new ArrayBuffer(-1)") }
        #expect(throws: JSError.self) { try context.evaluate("new ArrayBuffer(Infinity)") }
        #expect(throws: JSError.self) { try context.evaluate("new ArrayBuffer(2 ** 53)") }

        let source = try context.interpreter.makeArrayBuffer(copying: [1, 2, 3, 4])
        context.setGlobal("source", value: .object(source))
        guard case .object(let sliced) = try context.evaluate("source.slice(1, -1)") else {
            Issue.record("ArrayBuffer.prototype.slice did not return an object")
            return
        }
        try context.interpreter.replaceArrayBufferBytes(.object(source), with: [9], at: 1)
        #expect(try context.interpreter.copiedArrayBufferBytes(.object(sliced)) == [2, 3])

        try context.interpreter.detachArrayBuffer(.object(source))
        #expect(try context.evaluate("source.byteLength").description == "0")
        #expect(try context.evaluate("source.detached").description == "true")
        #expect(throws: JSError.self) { try context.evaluate("source.slice(0)") }
        #expect(throws: JSError.self) {
            try context.interpreter.copiedArrayBufferBytes(.object(source))
        }
    }

    @Test("host ArrayBuffer copies remain readable in their owning realm")
    func hostArrayBufferCopies() throws {
        let context = JSContext()
        let buffer = try context.makeArrayBuffer(copying: [0, 1, 127, 255])
        context.setGlobal("buffer", value: buffer)
        #expect(try context.evaluate("buffer instanceof ArrayBuffer && buffer.byteLength").description == "4")
        #expect(try context.copiedArrayBufferBytes(buffer) == [0, 1, 127, 255])
    }

    @Test("ArrayBuffer slices use the receiving realm and invalidate released source storage")
    func arrayBufferCrossRealmLifetime() throws {
        let source = JSContext()
        let target = JSContext()
        let buffer = try source.evaluate("new ArrayBuffer(4)")
        target.setGlobal("buffer", value: buffer)
        #expect(
            try target.evaluate("ArrayBuffer.prototype.slice.call(buffer, 1).byteLength").description == "3"
        )
        source.invalidate()
        #expect(throws: JSError.self) {
            try target.evaluate("ArrayBuffer.prototype.slice.call(buffer, 0)")
        }
    }

    @Test("typed views share backing bytes, preserve overlaps, and validate detached ranges")
    func typedViews() throws {
        let context = JSContext()
        let output = try context.evaluate(
            """
                const values = new Uint8Array([1, 2, 3, 4]);
                values.set(values.subarray(0, 3), 1);
                const bytes = new ArrayBuffer(12);
                const view = new Uint8Array(bytes, 2, 4);
                view[0] = 258;
                view[1] = -1;
                const data = new DataView(bytes);
                data.setInt16(2, -2, true);
                data.setFloat32(4, 1.5, true);
                data.setUint32(8, 0x01020304);
                values[0] + ',' + values[1] + ',' + values[2] + ',' + values[3] + ';' +
                    view[0] + ',' + view[1] + ',' + view[2] + ',' + view[3] + ';' +
                    data.getFloat32(4, true) + ',' + data.getUint32(8) + ';' +
                    (view.buffer === bytes) + ',' + view.byteOffset + ',' + view.byteLength + ',' +
                    view.length + ',' + ArrayBuffer.isView(view) + ',' + ArrayBuffer.isView(data)
            """
        )
        #expect(output.description == "1,1,2,3;254,255,0,0;1.5,16909060;true,2,4,4,true,true")
        #expect(
            try context.evaluate(
                """
                const tail = new Uint8Array(new ArrayBuffer(2 ** 26 + 1), 2 ** 26);
                tail[0] += 7;
                tail[0]
                """
            ).description == "7"
        )
        let byteSource = try context.interpreter.bufferSource(
            of: try context.evaluate("view"),
            operation: "test"
        )
        #expect(try byteSource.copiedBytes() == [254, 255, 0, 0])
        try byteSource.replaceBytes([7], at: 2)
        #expect(try context.evaluate("view[2]").description == "7")
        #expect(
            try context.evaluate("data.setUint16(1, 0x1234); data.getUint16(1)").description == "4660"
        )
        #expect(try context.evaluate("data.setInt32(0, -1); data.getInt32(0)").description == "-1")
        #expect(throws: JSError.self) { try context.evaluate("data.getFloat64(5)") }
        #expect(try context.evaluate("Object.keys(new Uint8Array(2)).join(',')").description == "0,1")
        #expect(
            try context.evaluate("let outside = new Uint8Array(1); outside[1] = 9; outside[1]").description
                == "undefined"
        )
        #expect(
            try context.evaluate(
                "let indexed = new Uint8Array(1); indexed[-1] = 9; indexed['01'] = 4; indexed[-1] === undefined && indexed['01'] === 4"
            ).description == "true"
        )
        #expect(throws: JSError.self) { try context.evaluate("new Uint8Array(new ArrayBuffer(2), 3)") }
        #expect(throws: JSError.self) { try context.evaluate("new DataView(new ArrayBuffer(2), 1, 2)") }

        let backing = try context.evaluate(
            "const detached = new ArrayBuffer(2); const detachedTyped = new Uint8Array(detached); const detachedData = new DataView(detached); detached"
        )
        try context.evaluate(
            "const iterator = detachedTyped.values(); const words = new Int16Array(detached)"
        )
        context.setHostFunction("detach") { [unowned context] _ in
            try context.detachArrayBuffer(backing)
            return .number(0)
        }
        #expect(throws: JSError.self) {
            try context.evaluate("detachedTyped.fill({ valueOf: detach }, 1, 0)")
        }
        #expect(
            try context.evaluate("detachedTyped[0] === undefined && detachedTyped.length === 0").description
                == "true"
        )
        #expect(
            try context.evaluate("words[0] === undefined && words.byteLength === 0").description == "true"
        )
        #expect(throws: JSError.self) { try context.evaluate("new Uint16Array(detached)") }
        #expect(throws: JSError.self) { try context.evaluate("detachedData.getUint8(0)") }
        #expect(throws: JSError.self) { try context.evaluate("iterator.next()") }
        #expect(throws: JSError.self) { try context.evaluate("Uint8Array.from(detachedTyped)") }
        #expect(throws: JSError.self) {
            try context.evaluate("Uint8Array.from.call(function() { return detachedTyped; }, [])")
        }
    }

    @Test("TypedArray.of and prototype iteration, search, stringification, sort, and copy methods")
    func typedArrayMethods() throws {
        let context = JSContext()
        let staticAndLengths = try context.evaluate(
            """
            const TA = Object.getPrototypeOf(Uint8Array);
            const TP = Object.getPrototypeOf(Uint8Array.prototype);
            class Bytes extends Uint8Array {}
            const created = Bytes.of(1, 258, -1);
            const bigOf = BigInt64Array.of(-2n, 5n);
            const lengths = [
                TA.of.length, TP.map.length, TP.filter.length, TP.forEach.length,
                TP.every.length, TP.some.length, TP.find.length, TP.findIndex.length,
                TP.findLast.length, TP.findLastIndex.length, TP.reduce.length, TP.reduceRight.length,
                TP.indexOf.length, TP.lastIndexOf.length, TP.includes.length, TP.at.length,
                TP.join.length, TP.toString.length, TP.reverse.length, TP.copyWithin.length,
                TP.sort.length, TP.toReversed.length, TP.toSorted.length, TP.with.length,
            ];
            [
                created instanceof Bytes,
                created.join(','),
                Uint8Array.of().length,
                bigOf.join(','),
                TP.toString === Array.prototype.toString,
                lengths.join(','),
            ].join('|')
            """
        )
        #expect(
            staticAndLengths.description
                == "true|1,2,255|0|-2,5|true|0,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,0,0,2,1,0,1,2"
        )
        for badOf in [
            "Uint8Array.of.call(() => {}, 1)",
            "Uint8Array.of.call(Array, 1)",
            "Uint8Array.of.call(function() { return new Uint8Array(0); }, 1)",
            "BigInt64Array.of(1)",
        ] {
            #expect(throws: JSError.self) { try context.evaluate(badOf) }
        }

        let iterationAndSearch = try context.evaluate(
            """
            const nums = new Int32Array([2, 5, 8, 5, 11]);
            const seen = [];
            nums.forEach(function (v, i, a) { seen.push(v + i + this.bias + (a === nums ? 0 : 99)); }, { bias: 1 });
            const doubled = nums.map(function (v) { return v * this.scale; }, { scale: 2 });
            const fives = nums.filter(v => v >= 5);
            const bigs = new BigInt64Array([10n, -20n, 30n, -20n]);
            const bigMapped = bigs.map(v => v * 2n);
            const bigFiltered = bigs.filter(v => v < 0n);
            const floats = new Float64Array([NaN, -0, 1, 2, 1]);
            const customJoin = new Uint8Array([4, 5]);
            customJoin.join = () => 'custom';
            [
                seen.join(','),
                doubled.join(','),
                fives.join(','),
                nums.every(v => v > 0),
                nums.every(v => v < 10),
                nums.some(v => v > 10),
                nums.some(v => v < 0),
                nums.find(v => v > 4),
                nums.findIndex(v => v > 4),
                nums.findLast(v => v < 10),
                nums.findLastIndex(v => v === 5),
                nums.reduce((a, b) => a + b),
                nums.reduceRight((a, b) => a - b, 100),
                new Int32Array().reduce(() => 1, undefined) === undefined,
                bigMapped.toString(),
                bigFiltered.join('|'),
                bigs.findLast(v => v > 0n),
                bigs.findLastIndex(v => v === -20n),
                bigs.reduce((a, b) => a + b),
                bigs.reduceRight((a, b) => a - b),
                bigs.indexOf(-20n),
                bigs.indexOf(-20),
                bigs.lastIndexOf(-20n),
                bigs.includes(30n),
                bigs.includes(30),
                bigs.at(-2),
                floats.indexOf(NaN),
                floats.lastIndexOf(NaN),
                floats.includes(NaN),
                floats.indexOf(+0),
                floats.includes(+0),
                floats.indexOf(1, 3),
                floats.indexOf(1, -2),
                floats.lastIndexOf(1, 3),
                floats.lastIndexOf(1, undefined),
                floats.at(-1),
                floats.at(9) === undefined,
                customJoin.toString(),
                Array.from(new Uint8Array([7, 8]).keys()).join(','),
                Array.from(new Uint8Array([7, 8]).entries()).map(e => e.join(':')).join(','),
            ].join(';')
            """
        )
        #expect(
            iterationAndSearch.description
                == "3,7,11,9,16;4,10,16,10,22;5,8,5,11;true;false;true;false;5;1;5;3;31;69;true;20,-40,60,-40;-20|-20;30;3;0;-40;1;-1;3;true;false;30;-1;-1;true;1;true;4;4;2;-1;1;true;custom;0,1;0:7,1:8"
        )
        #expect(throws: JSError.self) { try context.evaluate("new Uint8Array().reduce((a, b) => a + b)") }
        #expect(throws: JSError.self) {
            try context.evaluate("new Uint8Array().reduceRight((a, b) => a + b)")
        }

        let mutationAndCopy = try context.evaluate(
            """
            const revBase = new Int32Array([0, 10, 20, 30, 40]);
            const revSub = revBase.subarray(1, 4);
            const revRet = revSub.reverse();
            const cw1 = new Uint8Array([1, 2, 3, 4, 5]).copyWithin(1, 0, 3);
            const cw2 = new Uint8Array([1, 2, 3, 4, 5]).copyWithin(0, 1, 4);
            const cw3 = new BigInt64Array([1n, 2n, 3n, 4n, 5n]).copyWithin(-2, -3, -1);
            const numSort = new Uint8Array([10, 2, 1, 20]).sort();
            const fSort = new Float64Array([NaN, +0, 2, -0, -Infinity, NaN, Infinity, -1]).sort();
            const bigSort = new BigInt64Array([10n, -2n, 1n, -20n, 0n]).sort();
            const ubigSort = new BigUint64Array([10n, 2n, 0n, 18446744073709551615n]).sort();
            const stable = new Int32Array([21, 10, 22, 12, 23, 11]).sort(
                (a, b) => Math.floor(a / 10) - Math.floor(b / 10)
            );
            const nanCmp = new Int32Array([3, 1, 2]).sort(() => NaN);
            const bigCmp = new BigInt64Array([1n, 5n, -3n]).sort((a, b) => a > b ? -1 : a < b ? 1 : 0);
            const orig = new Int16Array([30, 10, 20]);
            const toRev = orig.toReversed();
            const toSort = orig.toSorted();
            const withNeg = orig.with(-1, 99);
            const bigOrig = new BigInt64Array([3n, 1n, 2n]);
            const bigWith = bigOrig.with(1, -9n);
            [
                revRet === revSub,
                revBase.join(','),
                cw1.join(','),
                cw2.join(','),
                cw3.join(','),
                numSort.join(','),
                fSort[0] === -Infinity && fSort[1] === -1 && Object.is(fSort[2], -0) && Object.is(fSort[3], 0)
                    && fSort[4] === 2 && fSort[5] === Infinity && Number.isNaN(fSort[6]) && Number.isNaN(fSort[7]),
                bigSort.join(','),
                ubigSort.join(','),
                stable.join(','),
                nanCmp.join(','),
                bigCmp.join(','),
                orig.join(','),
                toRev.join(','),
                toSort.join(','),
                withNeg.join(','),
                bigOrig.join(','),
                bigWith.join(','),
                bigOrig.toReversed().join(','),
                bigOrig.toSorted().join(','),
            ].join('|')
            """
        )
        #expect(
            mutationAndCopy.description
                == "true|0,30,20,10,40|1,1,2,3,5|2,3,4,4,5|1,2,3,3,4|1,2,10,20|true|-20,-2,0,1,10|0,2,10,18446744073709551615|10,12,11,21,22,23|3,1,2|5,1,-3|30,10,20|20,10,30|10,20,30|30,10,99|3,1,2|3,-9,2|2,1,3|1,2,3"
        )
        #expect(throws: JSError.self) {
            try context.evaluate("new BigInt64Array([2n, 1n]).sort((a, b) => a - b)")
        }
        #expect(throws: JSError.self) { try context.evaluate("new Uint8Array([1, 2]).with(2, 9)") }
        #expect(throws: JSError.self) { try context.evaluate("new Uint8Array([1, 2]).with(-3, 9)") }
        #expect(
            try context.evaluate(
                """
                let errName = '';
                try { new BigInt64Array([1n]).with(9, 5); } catch (e) { errName = e.name; }
                errName
                """
            ).description == "TypeError"
        )
    }

    @Test("TypedArray methods honor Symbol.species, validate receivers, and reject detached buffers")
    func typedArraySpeciesAndDetached() throws {
        let context = JSContext()
        let speciesResult = try context.evaluate(
            """
            class Sub extends Uint8Array {}
            class FloatSpecies extends Uint8Array {
                static get [Symbol.species]() { return Float64Array; }
            }
            class BadBigSpecies extends Uint8Array {
                static get [Symbol.species]() { return BigInt64Array; }
            }
            const sub = new Sub([3, 1, 2]);
            const fs = new FloatSpecies([1, 2]);
            const mappedSub = sub.map(x => x * 2);
            const filteredSub = sub.filter(x => x > 1);
            const mappedFloat = fs.map(x => x + 0.5);
            const revCopy = sub.toReversed();
            const sortCopy = sub.toSorted();
            const withCopy = sub.with(0, 9);
            [
                mappedSub instanceof Sub,
                mappedSub.join(','),
                filteredSub instanceof Sub,
                filteredSub.join(','),
                mappedFloat instanceof Float64Array,
                mappedFloat.join(','),
                revCopy instanceof Uint8Array && !(revCopy instanceof Sub),
                sortCopy instanceof Uint8Array && !(sortCopy instanceof Sub),
                withCopy instanceof Uint8Array && !(withCopy instanceof Sub),
            ].join('|')
            """
        )
        #expect(speciesResult.description == "true|6,2,4|true|3,2|true|1.5,2.5|true|true|true")
        #expect(throws: JSError.self) { try context.evaluate("new BadBigSpecies([1]).map(x => x)") }
        #expect(throws: JSError.self) { try context.evaluate("new BadBigSpecies([1]).filter(() => true)") }
        #expect(throws: JSError.self) {
            try context.evaluate("Uint8Array.prototype.map.call([1, 2], x => x)")
        }
        #expect(throws: JSError.self) {
            try context.evaluate("Uint8Array.prototype.sort.call({}, () => 0)")
        }
        #expect(throws: JSError.self) {
            try context.evaluate("Uint8Array.prototype.sort.call(new Uint8Array([1, 2]), 42)")
        }

        let detachedBuffer = try context.evaluate(
            "const detBuf = new ArrayBuffer(4); const detView = new Uint8Array(detBuf); detBuf"
        )
        try context.detachArrayBuffer(detachedBuffer)
        for call in [
            "detView.map(x => x)", "detView.filter(() => true)", "detView.forEach(() => {})",
            "detView.every(() => true)", "detView.some(() => true)", "detView.find(() => true)",
            "detView.findIndex(() => true)", "detView.findLast(() => true)",
            "detView.findLastIndex(() => true)", "detView.reduce((a, b) => a + b, 0)",
            "detView.reduceRight((a, b) => a + b, 0)", "detView.indexOf(0)", "detView.lastIndexOf(0)",
            "detView.includes(0)", "detView.at(0)", "detView.join(',')", "detView.toString()",
            "detView.toLocaleString()", "detView.reverse()", "detView.copyWithin(0, 1)", "detView.sort()",
            "detView.toReversed()", "detView.toSorted()", "detView.with(0, 1)", "detView.keys()",
            "detView.entries()",
        ] {
            #expect(throws: JSError.self) { try context.evaluate(call) }
        }

        context.setHostFunction("detachTarget") { [unowned context] arguments in
            if let buffer = arguments.first { try context.detachArrayBuffer(buffer) }
            return .number(0)
        }
        let midDetach = try context.evaluate(
            """
            function caughtName(fn) {
                try { fn(); return 'ok'; } catch (e) { return e.name; }
            }
            const sortErr = caughtName(() => {
                const a = new Uint8Array([2, 1]);
                a.sort(() => { detachTarget(a.buffer); return 1; });
            });
            const cwThrow = caughtName(() => {
                const a = new Uint8Array([1, 2, 3]);
                a.copyWithin(0, { valueOf() { detachTarget(a.buffer); return 1; } });
            });
            const cwEmpty = caughtName(() => {
                const a = new Uint8Array([1, 2, 3]);
                a.copyWithin(0, 2, { valueOf() { detachTarget(a.buffer); return 1; } });
            });
            const withErr = caughtName(() => {
                const a = new Uint8Array([1, 2]);
                a.with(0, { valueOf() { detachTarget(a.buffer); return 9; } });
            });
            const idxDetached = (() => {
                const a = new Uint8Array([1, 2]);
                return a.indexOf(undefined, { valueOf() { detachTarget(a.buffer); return 0; } });
            })();
            const incDetached = (() => {
                const a = new Uint8Array([1, 2]);
                return a.includes(undefined, { valueOf() { detachTarget(a.buffer); return 0; } });
            })();
            [sortErr, cwThrow, cwEmpty, withErr, idxDetached, incDetached].join('|')
            """
        )
        // ECMA-262 §23.2.3.29 ignores the sorted values when the comparator detached the buffer.
        #expect(midDetach.description == "ok|TypeError|ok|RangeError|-1|true")
    }

    @Test("host buffer-source bridges preserve view ranges and reject detached storage")
    func hostBufferSources() throws {
        let context = JSContext()
        let view = try context.evaluate("const bytes = new Uint8Array([0, 65, 66, 0]); bytes.subarray(1, 3)")

        #expect(try context.bufferSourceBytes(view, operation: "test") == [65, 66])
        #expect(try context.uint8ArrayByteLength(view, operation: "test") == 2)
        try context.replaceUint8ArrayBytes([67], in: view, at: 1, operation: "test")
        #expect(try context.bufferSourceBytes(view, operation: "test") == [65, 67])
        #expect(throws: JSError.self) {
            try context.replaceUint8ArrayBytes([68], in: view, at: 2, operation: "test")
        }

        let clamped = try context.makeUint8ClampedArray(copying: [0, 1, 2, 3])
        context.setGlobal("clamped", value: clamped)
        let part = try context.evaluate("clamped[2] = 300; clamped.subarray(1, 3)")
        #expect(try context.uint8ClampedArrayBytes(part, operation: "test") == [1, 255])
        #expect(throws: JSError.self) { try context.uint8ClampedArrayBytes(view, operation: "test") }
        #expect(throws: JSError.self) { try context.uint8ArrayByteLength(part, operation: "test") }
        try context.detachArrayBuffer(context.evaluate("clamped.buffer"))
        #expect(throws: JSError.self) { try context.uint8ClampedArrayBytes(part, operation: "test") }

        let backing = try context.evaluate("bytes.buffer")
        try context.interpreter.detachArrayBuffer(backing)
        #expect(throws: JSError.self) { try context.bufferSourceBytes(view, operation: "test") }
        #expect(throws: JSError.self) { try context.uint8ArrayByteLength(view, operation: "test") }
        #expect(try context.bufferSourceBytes(view, operation: "test", detachedAsEmpty: true).isEmpty)
        #expect(try context.uint8ArrayByteLength(view, operation: "test", detachedAsEmpty: true) == 0)
        #expect(throws: JSError.self) {
            try context.uint8ArrayByteLength(backing, operation: "test", detachedAsEmpty: true)
        }
        #expect(throws: JSError.self) {
            try context.replaceUint8ArrayBytes([65], in: view, at: 0, operation: "test")
        }
    }

    @Test("parser checks nesting against the available stack")
    func practicalParserNesting() throws {
        let context = JSContext()
        func grouped(_ depth: Int) -> String {
            String(repeating: "(", count: depth) + "1" + String(repeating: ")", count: depth)
        }
        #expect(try context.evaluate(grouped(32)).description == "1")
        let calls = String(repeating: "id((", count: 22) + "7" + String(repeating: "))", count: 22)
        #expect(try context.evaluate("function id(value) { return value } " + calls).description == "7")
        let layers = 12
        let cells =
            String(repeating: "[{next: () => ", count: layers) + "7" + String(repeating: "}]", count: layers)
        let source = """
            let cell = \(cells);
            for (let i = 0; i < \(layers); i++) cell = cell[0].next();
            cell
            """
        #expect(try context.evaluate(source).description == "7")
        let nested = (0..<layers).reduce("1") { value, _ in "increment({ items: [\(value)] })" }
        let increment = "function increment(box) { return box.items[0] + 1 }"
        #expect(try context.evaluate(increment + nested).description == String(layers + 1))
        let spread = (0..<36).reduce("[0]") { value, _ in "box(...\(value))" }
        #expect(
            try context.evaluate("function box(n) { return [n + 1] } " + spread + "[0]").description == "36"
        )
        let arrays = String(repeating: "[", count: 50_000) + "1" + String(repeating: "]", count: 50_000)
        for source in [grouped(50_000), arrays] {
            #expect(throws: JSError.range("parser nesting is too deep")) { try context.checkSyntax(source) }
        }
        let operators = String(repeating: "!", count: 50_000)
        #expect(throws: JSError.self) { try context.evaluate("false && " + operators + "1") }
    }

    @Test("nested calls and expressions fit on a small worker stack")
    func nestedEvaluationOnSmallStack() throws {
        let nested = String(repeating: "id(", count: 18) + "1" + String(repeating: ")", count: 18)
        // Calls between functions that run as bytecode take no room on the native stack.
        let source = """
            function id(value) { return value; }
            function add(n, value) { return n ? value + add(n - 1, value) : 0; }
            function total(values) {
                if (values.length) {
                    return values.reduce((sum, value) => {
                        if (Array.isArray(value)) { return sum + total(value); }
                        return sum + value;
                    }, 0);
                }
                return 0;
            }
            let values = [1];
            for (let i = 0; i < 9; ++i) values = [values, 1];
            let error;
            try { add(-1, 1); } catch (e) { error = e.name; }
            [error, add(1000, 1), add(16, \(nested)), total(values)].join();
            """
        #expect(try evaluate(source, stackSize: 512 * 1024) == "RangeError,1000,16,10")
    }

    @Test("host construction uses the stack of the calling thread")
    func hostConstructionAcrossThreads() throws {
        let context = JSContext()
        guard case .object(let date) = try context.evaluate("Date") else {
            Issue.record("Expected a Date constructor")
            return
        }

        // Round-trip so one call always moves to a lower stack address.
        let result = withNativeStack(of: 1024 * 1024) {
            Result {
                let value = try context.construct(date, arguments: [.number(123)])
                context.setGlobal("first", value: value)
                return try context.evaluate("first.getTime()").description
            }
        }
        let first = try #require(result).get()
        #expect(first == "123")
        let second = try context.construct(date, arguments: [.number(456)])
        context.setGlobal("second", value: second)
        #expect(try context.evaluate("second.getTime()").description == "456")
    }

    @Test("calls and constructors have independent statement nesting")
    func statementDepthPerInvocation() throws {
        // Leave enough native stack to exercise syntax depth even in a debug build.
        let source = """
            function descend(n) {
                if (n > 0) {
                    if (new.target) {
                        return new descend(n - 1);
                    } else {
                        return descend(n - 1);
                    }
                }
                if (!new.target) throw 7;
                this.value = 42;
            }
            let caught;
            try { descend(28); } catch (value) { caught = value; }
            [caught, new descend(28).value].join();
            """
        #expect(try evaluate(source, stackSize: 2 * 1024 * 1024) == "7,42")
    }

    @Test("the length of a chain of logical operators does not add to the nesting")
    func longLogicalChains() throws {
        let source = """
            ['b || ', 'a && ', 'c ?? ', 'b || a && '].map(link => {
                const chain = link.repeat(2000) + '7';
                return new Function('a', 'b', 'c', `if (!(${chain})) return 0; return ${chain};`)(1, 0);
            }).join();
            """
        #expect(try evaluate(source, stackSize: 2 * 1024 * 1024) == "7,7,7,7")
    }

    @Test("a function runs on a small stack whatever nesting the parser has accepted")
    func nestedExpressionsOnSmallStack() throws {
        func nest(_ open: String, _ inner: String, _ close: String) -> String {
            String(repeating: open, count: 250) + inner + String(repeating: close, count: 250)
        }
        let definitions = """
            const id = value => value, x = 2;
            var results = [
                () => { let n = 0; for (let l = \(nest("[", "x", "]")); Array.isArray(l); l = l[0]) n++; return n; },
                () => \(nest("id(", "x", ")")),
                () => \(nest("1 + x * (", "1", ")")) > 2 ** 250,
                () => \(nest("x ? (", "9", ") : 0")),
            ];
            """
        let calls = "results.map(result => result()).join()"
        #expect(try evaluate(definitions, calls, stackSizes: 16 << 20, 512 << 10) == "250,2,true,9")
    }

    private func evaluate(_ source: String, stackSize: Int) throws -> String {
        try evaluate(source, stackSizes: stackSize)
    }

    /// Evaluates each source on a thread with a stack of its own size, one after the other in one context.
    private func evaluate(_ sources: String..., stackSizes: Int...) throws -> String {
        nonisolated(unsafe) var context: JSContext?
        var last = ""
        for (source, stackSize) in zip(sources, stackSizes) {
            let result = Mutex<Result<String, Error>?>(nil)
            let done = DispatchSemaphore(value: 0)
            let thread = Thread {
                defer { done.signal() }
                if context == nil {
                    context = JSContext()
                    context?.enableSourceTracking()
                }
                let evaluation = Result {
                    try context?.evaluate(source, sourceName: "nested.js").description ?? ""
                }
                result.withLock { $0 = evaluation }
            }
            thread.stackSize = stackSize
            thread.start()
            try #require(done.wait(timeout: .now() + 5) == .success)
            last = try result.withLock { try #require($0).get() }
        }
        return last
    }

    @Test("ordinary scripts and jobs have no implicit host quotas")
    func defaultExecution() throws {
        let context = JSContext()
        let source = String(repeating: " ", count: 1_000_001) + "42"
        #expect(try context.evaluate(source).description == "42")
        try context.checkSyntax(String(repeating: ";", count: 100_001))
        let chain = Array(repeating: "1", count: 40).joined(separator: "+")
        #expect(try context.evaluate(chain).description == "40")
        try context.evaluate(
            """
            let completed = 0;
            for (let i = 0; i < 1100; ++i) Promise.resolve().then(() => ++completed)
            """
        )
        #expect(try context.performMicrotaskCheckpoint().pendingJobs == 0)
        #expect(try context.evaluate("completed").description == "1100")
    }

    @Test("inspection and completion show stored properties without invoking getters")
    func completeInspection() throws {
        let context = JSContext()
        let value = try context.evaluate(
            """
            const box = { get hidden() { throw 1; } };
            for (let i = 0; i < 600; ++i) box["item" + i] = i;
            box
            """
        )
        #expect(context.completions(for: "box.item").count == 600)
        #expect(value.inspectedDescription.contains(#""item599": 599"#))
        guard case .object(let object) = value else {
            Issue.record("Expected object")
            return
        }
        #expect(object.inspectProperties(limit: 400).last?.name == "item398")
        #expect(object.inspectProperties().last?.name == "item599")
    }

    @Test("inspecting a host exception shows its name and message")
    func inspectHostException() throws {
        let context = JSContext()
        context.installHostException(
            "HostError",
            attributes: [("name", { .string($0.name) }), ("message", { .string($0.message) })]
        ) { _, _ in (JSHostException("LimitError", "too long"), [:]) }
        guard case .error("LimitError", "too long") = try context.evaluate("new HostError()").inspection
        else {
            Issue.record("Expected the exception's own name and message")
            return
        }
    }

    @Test("scripts read the attributes of a host exception through the getters of its prototype only")
    func hostExceptionAttributes() throws {
        let context = JSContext()
        context.installHostException("HostError", attributes: [("code", { .string($0.name) })]) { _, _ in
            (JSHostException("LimitError", "too long"), [:])
        }
        let result = try context.evaluate(
            """
            const error = new HostError(), names = Reflect.ownKeys(error);
            let foreign;
            try { Object.create(error).code; } catch (failure) { foreign = failure.name; }
            [error.code, names.includes('code'), foreign].join();
            """
        )
        #expect(result.description == "LimitError,false,TypeError")
    }

    @Test("a value that the host keeps for an object lives as long as the object, also in a cycle")
    func hostSlotLifetime() throws {
        let context = JSContext()
        let slot = JSHostSlot("partner")
        let other = JSHostSlot("partner")
        weak var kept: JSObject?
        do {
            guard case .object(let owner) = try context.evaluate("globalThis.owner = { name: 'owner' }"),
                case .object(let value) = try context.evaluate("({ owner })")
            else {
                Issue.record("expected objects")
                return
            }
            slot[owner] = .object(value)
            kept = value
            #expect(other[owner] == nil)
        }
        context.collectCycles()
        #expect(kept != nil)
        #expect(try context.evaluate("Reflect.ownKeys(owner).join()").description == "name")
        _ = try context.evaluate("owner = null")
        context.collectCycles()
        #expect(kept == nil)
    }

    @Test("source and token budgets apply when requested")
    func hostileSourceLimits() throws {
        let smallSourceBudget = JSContext(limits: .init(maximumSourceLength: 4))
        #expect(try smallSourceBudget.evaluate("'é'").description == "é")
        #expect(throws: JSError.budgetExceeded("source is larger than maximumSourceLength")) {
            try smallSourceBudget.evaluate("'é';")
        }

        #expect(throws: JSError.budgetExceeded("source is larger than maximumSourceLength")) {
            try smallSourceBudget.compileFunction(
                name: "f",
                parameters: "",
                body: "return 1",
                objectEnvironments: []
            )
        }
        let smallTokenBudget = JSContext(limits: .init(maximumTokens: 2))
        #expect(try smallTokenBudget.evaluate("1").description == "1")
        #expect(throws: JSError.budgetExceeded("token count is larger than maximumTokens")) {
            try smallTokenBudget.evaluate("1;")
        }
        #expect(throws: JSError.budgetExceeded("token count is larger than maximumTokens")) {
            try smallTokenBudget.evaluate("1; 'unterminated")
        }

        // A duplicate binding fails before the parser needs the next token.
        let declarationBudget = JSContext(limits: .init(maximumTokens: 4))
        #expect(throws: JSError.syntax("'a' has already been declared")) {
            try declarationBudget.checkSyntax("let a, a")
        }
        #expect(throws: JSError.budgetExceeded("token count is larger than maximumTokens")) {
            try declarationBudget.checkSyntax("let a, b")
        }
    }

    @Test("template interpolation honors configured maximumTokens")
    func templateInterpolationHonorsMaximumTokens() throws {
        let context = JSContext(limits: JSExecutionLimits(maximumTokens: 4))
        #expect(throws: JSError.budgetExceeded("token count is larger than maximumTokens")) {
            _ = try context.evaluate("`${1 + 2 + 3}`")
        }
    }

    @Test("callbacks retain callable identity and invoke with a receiver")
    func callbacksPreserveIdentityAndReceiver() throws {
        let context = JSContext()
        let function = try context.evaluate(
            "function listener(value) { return this.prefix + ':' + value; } listener"
        )
        let first = try context.callback(from: function)
        let second = try context.callback(from: function)
        let receiver = JSObject()
        receiver["prefix"] = .string("target")

        #expect(first == second)
        #expect(
            try context.invoke(first, this: .object(receiver), arguments: [.number(7)]).description
                == "target:7"
        )

        let arrow = try context.evaluate(
            "({ prefix: 'lexical:', make() { return value => this.prefix + value; } }).make()"
        )
        #expect(
            try context.invoke(
                try context.callback(from: arrow),
                this: .object(receiver),
                arguments: [.number(3)]
            )
            .description == "lexical:3"
        )

        let host = JSObject()
        host.defineHostFunction("answer") { _ in .number(9) }
        context.setGlobal("host", value: .object(host))
        #expect(
            try context.invoke(try context.callback(from: context.evaluate("host.answer"))).description == "9"
        )

        context.setHostFunction("makeTarget") { _ in
            let target = JSObject()
            target.defineHostFunction("listen") { _ in .number(4) }
            return .object(target)
        }
        let listener = try context.callback(from: context.evaluate("makeTarget().listen"))
        #expect(try context.invoke(listener).description == "4")

        let throwing = try context.callback(
            from: context.evaluate("function fail() { throw new TypeError('listener'); } fail")
        )
        #expect(throws: JSError.type("listener")) { try context.invoke(throwing) }
    }

    @Test("an object that outlives its context belongs to no other one")
    func objectsOfInvalidatedContext() throws {
        weak var released: JSRealm?
        do {
            var survivors: [JSObject] = []
            do {
                let context = JSContext()
                released = context.interpreter.realm
                let host = JSObject()
                context.setGlobal("host", value: .object(host))
                survivors.append(host)
                for source in [
                    "({ a: 1 })", "[1, 2]", "(function () {})", "new Proxy({}, {})", "Array.prototype",
                ] {
                    guard case .object(let object) = try context.evaluate(source) else {
                        Issue.record("expected an object")
                        return
                    }
                    survivors.append(object)
                }
                context.invalidate()
            }
            #expect(released != nil)
            // Many realms, because one of them could get the memory that another has given back.
            for _ in 0..<8 {
                let context = JSContext()
                for object in survivors {
                    #expect(object.realm === released)
                    #expect(throws: JSError.self) { try context.makeArray([.object(object)]) }
                    // What the embedding application still changes does not change that.
                    object["a"] = .number(1)
                    #expect(object["a"]?.description == "1")
                    object.removeOwn("a")
                    #expect(object["a"] == nil)
                    object["late"] = .object(JSObject())
                    #expect(throws: JSError.self) { try context.makeArray([.object(object)]) }
                    context.setGlobal("survivor", value: .object(object))
                    #expect(try context.evaluate("typeof survivor.late").description == "object")
                    object.removeOwn("late")
                }
                context.invalidate()
            }
        }
        #expect(released == nil)
    }

    @Test("a host object gets the realm and the shapes of the context it is first given to")
    func hostObjectsEnterRealm() throws {
        let context = JSContext()
        let realm = context.interpreter.realm
        let empty = JSObject()
        let function = JSNativeFunction(hostFunction: "missing", length: 1) { _ in .undefined }
        let filled = JSObject()
        filled["a"] = .number(1)
        for object in [empty, function, filled] {
            #expect(object.realm == nil)
            #expect(object.shapeID == 0)
            context.setGlobal("host", value: .object(object))
            #expect(object.realm === realm)
        }
        #expect(empty.shape === realm.shapes.root(.ordinary))
        #expect(function.shape === realm.shapes.functionRoot)
        #expect(filled.shape.isDictionary)
        context.setGlobal("empty", value: .object(empty))
        context.setGlobal("filled", value: .object(filled))
        #expect(
            try context.evaluate("empty.b = 2; filled.b = 3; [empty.b, filled.a, filled.b].join()")
                .description
                == "2,1,3"
        )
        #expect(empty.shape.realm === realm)
    }

    @Test(
        "an array keeps its length and elements in step when both of its ends change",
        arguments: [
            ("q.shift(); q.push(6); return q", "2,3,4,5,6|5"),
            ("q.shift(); q.shift(); q.pop(); return q", "3,4|2"),
            ("q.shift(); q.length = 6; return q", "2,3,4,5,,|6"),
            ("q.shift(); q.length = 6; q.push(7); return q", "2,3,4,5,,,7|7"),
            ("q.shift(); q.length = 6; q[4] = 6; q[5] = 7; q.push(8); return q", "2,3,4,5,6,7,8|7"),
            ("q.shift(); q.length = 2; q.push(9); return q", "2,3,9|3"),
            ("q.shift(); q.length = 0; q.push(1); return q", "1|1"),
            ("q.shift(); delete q[3]; return q", "2,3,4,|4"),
            ("q.shift(); delete q[1]; q.shift(); return q", ",4,5|3"),
            ("q.shift(); q[6] = 1; q.shift(); return q", "3,4,5,,,1|6"),
            ("q.shift(); q.unshift(8, 9); return q", "8,9,2,3,4,5|6"),
            ("q.shift(); q.shift(); q.splice(1, 1, 6, 7); return q", "3,6,7,5|4"),
            ("q.shift(); q.splice(0, 3); q.shift(); q.push(1); return q", "1|1"),
            ("q.shift(); q.reverse(); q.fill(0, 3); return q", "5,4,3,0|4"),
            ("while (q.shift()); q[0] = 1; return q", "1|1"),
            ("while (q.shift()); q.length = 2; q[0] = 1; return q", "1,|2"),
            ("const h = [1, , 3]; h[1] = 2; h.push(4); h.shift(); return h", "2,3,4|3"),
            ("const h = Array(3); h.fill(1); h.shift(); h.push(2); return h", "1,1,2|3"),
            (
                "for (let i = 6; i < 5000; i++) { q.push(i); q.shift() } return q",
                "4995,4996,4997,4998,4999|5"
            ),
        ]
    )
    func arrayEnds(body: String, expected: String) throws {
        let source =
            "(() => { const q = [1, 2, 3, 4, 5]; const r = (() => { \(body) })(); return r + '|' + r.length })()"
        #expect(try JSContext().evaluate(source).description == expected)
    }

    @Test("callbacks stay within their realm and invalidate with the context")
    func callbackRealmAndLifetime() throws {
        let first = JSContext()
        let function = try first.evaluate("value => value + 1")
        let callback = try first.callback(from: function)
        let second = JSContext()

        #expect(throws: JSError.self) {
            try second.compileFunction(name: "f", parameters: "", body: "", objectEnvironments: [function])
        }
        #expect(throws: JSError.self) { try second.callback(from: function) }
        #expect(throws: JSError.self) { try second.invoke(callback, arguments: [.number(1)]) }
        #expect(throws: JSError.self) { try first.callback(from: .number(1)) }

        let host = JSObject()
        first.setGlobal("host", value: .object(host))
        weak var retainedByListener: JSObject?
        do {
            let payload = JSObject()
            retainedByListener = payload
            host.defineHostFunction("listen") { _ in .object(payload) }
        }
        let listener = try first.callback(from: first.evaluate("host.listen"))
        #expect(retainedByListener != nil)
        first.invalidate()
        #expect(retainedByListener == nil)
        #expect(throws: JSError.self) { try first.invoke(listener) }
        first.invalidate()
        #expect(throws: JSError.self) { try first.invoke(callback, arguments: [.number(1)]) }
        #expect(throws: JSError.self) { try first.evaluate("1") }

        let deferred = JSContext()
        deferred.setHostFunction("dispose") { _ in
            deferred.invalidate()
            #expect(throws: JSError.self) { try deferred.evaluate("1") }
            return .undefined
        }
        let disposer = try deferred.callback(
            from: deferred.evaluate("function listener() { dispose(); return 'finished'; } listener")
        )
        #expect(try deferred.invoke(disposer).description == "finished")
        #expect(throws: JSError.self) { try deferred.evaluate("1") }
    }

    @Test("nested callback delivery shares the active execution budget")
    func callbackReentrancyIsBounded() throws {
        let context = JSContext(limits: .init(maximumSteps: 16, maximumCallDepth: 8))
        var callback: JSCallback?
        context.setHostFunction("deliver") { _ in
            try context.invoke(try #require(callback))
        }
        callback = try context.callback(
            from: context.evaluate("function listener() { return deliver(); } listener")
        )

        #expect(throws: JSError.budgetExceeded("maximumSteps reached")) {
            try context.invoke(try #require(callback))
        }
    }

    @Test("Promise resolvers are validated after the selected constructor returns")
    func promiseCapabilityExecutor() throws {
        let result = try JSContext().evaluate(
            """
            const events = [], accept = () => {}, decline = () => {};
            function Retry(run) {
              run();
              run(accept, decline);
            }
            function Partial(run) {
              run(undefined, 2);
              events.push("returned");
              try { run(accept, decline); } catch (e) { events.push(e.name); }
            }
            function Abrupt(run) {
              run(null, decline);
              throw "constructor";
            }
            const pair = Promise.withResolvers.call(Retry);
            events.push(pair.resolve === accept && pair.reject === decline);
            try { Promise.any.call(Partial, []); } catch (e) { events.push(e.name); }
            try { Promise.allSettled.call(Abrupt, []); } catch (e) { events.push(String(e)); }
            events.join()
            """
        )
        #expect(result.description == "true,returned,TypeError,TypeError,constructor")
    }

    @Test("Promise combinators share only their result callbacks across inputs")
    func promiseCombinatorCallbacks() throws {
        let context = JSContext()
        let result = try context.evaluate(
            """
            const accept = () => {}, decline = () => {};
            function Collect(run) { run(accept, decline); }
            Collect.resolve = value => value;
            const callbacks = [], input = { then(f, r) { callbacks.push([f, r]); } };
            function pattern(method) {
              callbacks.length = 0;
              method.call(Collect, [input, input]);
              const [first, second] = callbacks;
              return first.map((f, i) => f !== second[i] ? "per" :
                f === accept ? "accept" : f === decline ? "decline" : "other").join("/");
            }
            const kinds = [Promise.all, Promise.any, Promise.race, Promise.allSettled].map(pattern);
            const original = Promise.resolve;
            let outcome;
            callbacks.length = 0;
            Promise.resolve = Collect.resolve;
            try { Promise.race([input, input]).then(v => outcome = v, e => outcome = e); }
            finally { Promise.resolve = original; }
            const [first, second] = callbacks;
            first[0]({ then(resolve) { resolve("first"); } });
            second[1]("late");
            kinds.concat(first[0] === second[0], first[1] === second[1]).join()
            """
        )
        #expect(result.description == "per/decline,accept/per,accept/decline,per/per,true,true")
        _ = try context.performMicrotaskCheckpoint()
        #expect(try context.evaluate("outcome").description == "first")
    }

    @Test("Promise combinators preserve input order and settle through reactions")
    func promiseCombinators() throws {
        let context = JSContext()
        _ = try context.evaluate(
            """
            var trace = [];
            var resolveFirst, resolveSecond;
            var first = new Promise(resolve => resolveFirst = resolve);
            var second = new Promise(resolve => resolveSecond = resolve);
            Promise.all([first, second]).then(values => trace.push('all:' + values.join(',')));
            Promise.all([]).then(values => trace.push('all-empty:' + values.length));
            Promise.all([Promise.reject('blocked')]).catch(reason => trace.push('all-reject:' + reason));
            Promise.allSettled([Promise.resolve('yes'), Promise.reject('no')])
                .then(values => trace.push('settled:' + values[0].status + ':' + values[1].reason));
            Promise.race([Promise.resolve('winner'), Promise.reject('late')])
                .then(value => trace.push('race:' + value), reason => trace.push('race-failure:' + reason));
            Promise.any([Promise.reject('first'), Promise.resolve('any')])
                .then(value => trace.push('any:' + value));
            Promise.any([]).catch(error => trace.push('empty:' + error.name + ':' + error.errors.length));
            var rejectLeft, rejectRight;
            var left = new Promise((resolve, reject) => rejectLeft = reject);
            var right = new Promise((resolve, reject) => rejectRight = reject);
            Promise.any([left, right]).catch(error => trace.push('errors:' + error.errors.join(',')));
            Promise.race([]).then(value => trace.push('race-empty:' + value));
            Promise.all([{ then(resolve) { resolve('adopted'); } }])
                .then(values => trace.push('thenable:' + values[0]));
            var broken = { [Symbol.iterator]() { return { next() { throw 'broken'; } }; } };
            Promise.all(broken).catch(reason => trace.push('broken:' + reason));
            resolveSecond('second');
            resolveFirst('first');
            rejectRight('right');
            rejectLeft('left');
            """
        )

        #expect(try context.evaluate("trace.length").description == "0")
        _ = try context.performMicrotaskCheckpoint()
        let trace = try context.evaluate("trace.join('|')").description
        #expect(
            trace
                == "all-empty:0|empty:AggregateError:0|broken:broken|all-reject:blocked|settled:fulfilled:no|race:winner|any:any|all:first,second|errors:left,right|thenable:adopted",
            "got \(trace)"
        )

        // Mid-loop Promise.prototype.then mutation must be observed on subsequent primitive and Promise items.
        _ = try context.evaluate(
            """
            var edgeLog = [];
            (function () {
                const origThen = Promise.prototype.then;
                const origResolve = Promise.resolve;
                let step = 0;
                const iter = {
                    [Symbol.iterator]() {
                        return {
                            next() {
                                step++;
                                if (step === 1) return { value: 1, done: false };
                                if (step === 2) {
                                    Promise.prototype.then = function (onF, onR) {
                                        edgeLog.push('patched-then:' + step);
                                        return origThen.call(this, onF, onR);
                                    };
                                    Promise.resolve = function () {
                                        edgeLog.push('patched-resolve');
                                        return origResolve.call(this, 99);
                                    };
                                    return { value: 2, done: false };
                                }
                                if (step === 3) return { value: origResolve.call(Promise, 3), done: false };
                                return { value: undefined, done: true };
                            }
                        };
                    }
                };
                try {
                    Promise.all(iter).then(v => edgeLog.push('res:' + v.join(',')));
                } finally {
                    Promise.prototype.then = origThen;
                    Promise.resolve = origResolve;
                }
                // Subclassed Promise and non-Promise receivers exercise direct-body fallbacks.
                class SubPromise extends Promise {}
                const sub = SubPromise.resolve('sub');
                edgeLog.push('sub-is:' + (sub instanceof SubPromise));
                SubPromise.resolve(1).then(x => edgeLog.push('sub-then:' + x));
                Promise.reject('handled-direct').catch(e => edgeLog.push('catch:' + e));
                let nonPromiseErr = '';
                try { Promise.prototype.then.call({}, () => {}); } catch (e) { nonPromiseErr = e.name; }
                let nonPromiseCatchErr = '';
                try { Promise.prototype.catch.call(42, () => {}); } catch (e) { nonPromiseCatchErr = e.name; }
                edgeLog.push('err:' + nonPromiseErr + ',' + nonPromiseCatchErr);
                // Custom iterator with getters, Proxy, shape change, and non-object result.
                let i = 0;
                const getterIter = {
                    [Symbol.iterator]() {
                        return {
                            next() {
                                i++;
                                if (i === 1) return { get done() { return false; }, get value() { return 'g1'; } };
                                if (i === 2) return new Proxy({ value: 'p2', done: false }, { get: (t, k) => t[k] });
                                if (i === 3) return { done: false, extra: 1, value: 's3' };
                                return { done: true, value: undefined };
                            }
                        };
                    }
                };
                const collected = [];
                for (const v of getterIter) collected.push(v);
                edgeLog.push('iter:' + collected.join(','));
                let badIterErr = '';
                try {
                    for (const _ of { [Symbol.iterator]() { return { next() { return 123; } }; } }) {}
                } catch (e) { badIterErr = e.name; }
                edgeLog.push('bad-iter:' + badIterErr);
                // Recursive yield* with custom next/return/throw.
                const delegateLog = [];
                function makeDelegate() {
                    let n = 0;
                    return {
                        [Symbol.iterator]() { return this; },
                        next(v) { delegateLog.push('n:' + v); n++; return n === 1 ? { value: 'd1', done: false } : { value: 'd-end', done: true }; },
                        return(v) { delegateLog.push('r:' + v); return { value: 'r-end', done: true }; },
                        throw(e) { delegateLog.push('t:' + e); return { value: 't-end', done: true }; }
                    };
                }
                function* inner(d) { return yield* d; }
                function* outer(d) { return yield* inner(d); }
                const g1 = outer(makeDelegate());
                edgeLog.push('y1:' + g1.next().value + ',' + g1.next('a').value);
                const g2 = outer(makeDelegate());
                g2.next();
                edgeLog.push('y2:' + g2.return('b').value);
                const g3 = outer(makeDelegate());
                g3.next();
                edgeLog.push('y3:' + g3.throw('c').value);
                edgeLog.push('dlog:' + delegateLog.join(','));
            })();
            """
        )
        _ = try context.performMicrotaskCheckpoint()
        let edgeSummary = try context.evaluate("edgeLog.join('|')").description
        #expect(
            edgeSummary
                == "patched-then:2|patched-then:3|patched-then:4|sub-is:true|err:TypeError,TypeError|iter:g1,p2,s3|bad-iter:TypeError|y1:d1,d-end|y2:r-end|y3:t-end|dlog:n:undefined,n:a,n:undefined,r:b,n:undefined,t:c|sub-then:1|catch:handled-direct|res:1,2,3",
            "got \(edgeSummary)"
        )
    }

    @Test("Promise combinators bound unending synchronous iterators")
    func promiseCombinatorIteratorBounds() throws {
        let context = JSContext(limits: .init(maximumSteps: 64, maximumQueuedJobs: 2))
        #expect(throws: JSError.budgetExceeded("maximumQueuedJobs reached")) {
            try context.evaluate(
                """
                var closed = 0;
                var unending = { [Symbol.iterator]() { return {
                    next() { return { value: new Promise(function() {}), done: false }; },
                    return() { closed++; return {}; }
                }; } };
                Promise.race(unending);
                """
            )
        }
        #expect(try context.evaluate("closed").description == "1")
    }

    @Test("host promise settlement waits for a checkpoint and only settles once")
    func hostPromiseSettlement() throws {
        let context = JSContext()
        let promise = try context.makePromise()
        context.setGlobal("pending", value: promise.value)
        _ = try context.evaluate("var trace = ''; pending.then(value => trace = value)")

        try context.resolve(promise, with: .string("first"))
        try context.reject(promise, typeError: "late failure")
        #expect(try context.evaluate("trace").description == "")
        #expect(try context.performMicrotaskCheckpoint().uncaughtErrors == [])
        #expect(try context.evaluate("trace").description == "first")

        let adopted = try context.makePromise()
        context.setGlobal("adopted", value: adopted.value)
        _ = try context.evaluate("adopted.then(value => trace += ':' + value)")
        let thenable = try context.evaluate("({ then(resolve) { resolve('adopted'); } })")
        try context.resolve(adopted, with: thenable)
        try context.reject(adopted, typeError: "late adoption failure")
        _ = try context.performMicrotaskCheckpoint()
        #expect(try context.evaluate("trace").description == "first:adopted")
    }

    @Test("host promise reactions preserve FIFO order even if script replaces the Promise intrinsics")
    func hostPromiseReactions() throws {
        let context = JSContext()
        var trace: [String] = []
        func record(_ result: Result<JSValue, any Error>) throws {
            trace.append(try result.get().description)
        }
        let pending = try context.makePromise()
        context.setGlobal("pending", value: pending.value)
        context.setHostFunction("record") { args in
            trace.append(args[0].description)
            return .undefined
        }
        try context.evaluate("pending.then(() => record('before'))")
        try context.observePromise(pending.value, record)
        let ready = try context.evaluate(
            """
            pending.then(() => record("after"));
            const ready = Promise.resolve("ready");
            Promise.resolve = Promise.prototype.then = () => { throw 1; };
            globalThis.Promise = null;
            ready
            """
        )
        try context.observePromise(.string("plain"), record)
        try context.observePromise(ready, record)
        let thenable = try context.evaluate(
            "({ then(resolve, reject) { resolve('once'); reject('late'); resolve('again'); throw 2; } })"
        )
        try context.observePromise(thenable, record)
        try context.resolve(pending, with: .string("pending"))
        #expect(trace.isEmpty)
        #expect(try context.performMicrotaskCheckpoint().uncaughtErrors == [])
        #expect(trace == ["plain", "ready", "before", "pending", "after", "once"])
    }

    @Test("host promise observers forward the original rejection, including throwing thenables")
    func hostPromiseRejection() throws {
        let context = JSContext()
        var unhandled = JSPendingRejections<String>(limit: 8)
        context.promiseRejectionTracker = { event in unhandled.track(event) { $0.description } }
        try context.evaluate("const reason = {}, seen = []")
        for source in [
            "Promise.reject(reason)", "({ get then() { throw reason; } })", "({ then() { throw reason; } })",
        ] {
            let target = try context.makePromise()
            context.setGlobal("target", value: target.value)
            try context.evaluate("target.catch(error => seen.push(error === reason))")
            try context.observePromise(context.evaluate(source)) { result in
                guard case .failure(let error) = result else { return }
                try context.reject(target, because: error)
            }
        }
        #expect(try context.performMicrotaskCheckpoint().uncaughtErrors == [])
        #expect(try context.evaluate("seen.join()").description == "true,true,true")
        #expect(unhandled.drain().isEmpty)
    }

    @Test("host promise failure and JSON parsing use JavaScript values")
    func hostPromiseFailureAndJSON() throws {
        let context = JSContext()
        let failure = try context.makePromise()
        let parsed = try context.makePromise()
        let invalid = try context.makePromise()
        // A host can deliver JSON before the realm has evaluated any script.
        try context.resolve(parsed, json: "{\"item\": 7}")
        try context.reject(failure, typeError: "unavailable")
        context.setGlobal("failure", value: failure.value)
        context.setGlobal("parsed", value: parsed.value)
        context.setGlobal("invalid", value: invalid.value)
        _ = try context.evaluate(
            "var trace = ''; failure.catch(error => trace += error.name); parsed.then(value => trace += ':' + value.item); invalid.catch(error => trace += ':' + error.name)"
        )

        try context.resolve(invalid, json: "{")
        _ = try context.performMicrotaskCheckpoint()
        #expect(try context.evaluate("trace").description == "TypeError:7:SyntaxError")

        let other = JSContext()
        #expect(throws: JSError.type("host promise belongs to a different context")) {
            try other.resolve(parsed, with: .undefined)
        }
        #expect(throws: JSError.type("promise input belongs to a different context")) {
            try other.observePromise(parsed.value) { _ in }
        }
        let owner = try context.makeObject()
        #expect(throws: JSError.type("promise observer belongs to a different context")) {
            try other.observePromise(.undefined, retaining: owner) { _ in }
        }
        let failureReason = try JSStoredError(context.rejectionReason(.object(owner)))
        #expect(throws: JSError.type("rejection reason belongs to a different context")) {
            try other.reject(other.makePromise(), because: failureReason.error)
        }
        context.invalidate()
        #expect(throws: JSError.host("context is invalidated")) {
            try context.resolve(parsed, with: .undefined)
        }
        #expect(throws: JSError.host("context is invalidated")) {
            try context.observePromise(.undefined) { _ in }
        }
    }

    @Test("host microtasks report errors and continue in their shared FIFO")
    func microtaskDelivery() throws {
        let context = JSContext()
        _ = try context.evaluate("var trace = []")
        let failing = try context.callback(
            from: context.evaluate("function failing() { throw new TypeError('job'); } failing")
        )
        let succeeding = try context.callback(
            from: context.evaluate("function succeeding() { trace.push('after'); } succeeding")
        )

        try context.enqueueMicrotask(failing)
        try context.observePromise(.undefined) { _ in throw JSError.type("observer") }
        try context.enqueueMicrotask(succeeding)
        let checkpoint = try context.performMicrotaskCheckpoint()

        #expect(checkpoint.jobsRun == 3)
        #expect(checkpoint.pendingJobs == 0)
        #expect(checkpoint.uncaughtErrors == [.type("job"), .type("observer")])
        #expect(try context.evaluate("trace.join(',')").description == "after")
    }

    @Test("microtask checkpoints retain later work at their execution boundaries")
    func microtaskLimitsAndReentrancy() throws {
        let context = JSContext(
            limits: .init(maximumSteps: 12, maximumQueuedJobs: 2, maximumJobsPerCheckpoint: 2)
        )
        _ = try context.evaluate("var trace = []")
        let busy = try context.callback(from: context.evaluate("function busy() { while (true) {} } busy"))
        let succeeding = try context.callback(
            from: context.evaluate("function succeeding() { trace.push('after'); } succeeding")
        )
        try context.enqueueMicrotask(busy)
        try context.enqueueMicrotask(succeeding)
        let limited = try context.performMicrotaskCheckpoint()
        #expect(limited.jobsRun == 1)
        #expect(limited.pendingJobs == 1)
        #expect(limited.uncaughtErrors == [.budgetExceeded("maximumSteps reached")])
        #expect(try context.performMicrotaskCheckpoint().pendingJobs == 0)
        #expect(try context.evaluate("trace.join(',')").description == "after")

        try context.enqueueMicrotask(succeeding)
        try context.enqueueMicrotask(succeeding)
        #expect(throws: JSError.budgetExceeded("maximumQueuedJobs reached")) {
            try context.enqueueMicrotask(succeeding)
        }

        _ = try context.performMicrotaskCheckpoint()
        var nested: JSJobCheckpoint?
        context.setHostFunction("reenter") { _ in
            nested = try context.performMicrotaskCheckpoint()
            return .undefined
        }
        let reentering = try context.callback(
            from: context.evaluate("function reentering() { reenter(); } reentering")
        )
        try context.enqueueMicrotask(reentering)
        try context.enqueueMicrotask(succeeding)
        #expect(try context.performMicrotaskCheckpoint().jobsRun == 2)
        #expect(
            nested == JSJobCheckpoint(jobsRun: 0, pendingJobs: 1, uncaughtErrors: [], reachedJobLimit: false)
        )

        let fanout = JSContext(
            limits: .init(maximumSteps: 10_000, maximumQueuedJobs: 2, maximumJobsPerCheckpoint: 10)
        )
        var repeating: JSCallback?
        fanout.setHostFunction("enqueueTwice") { _ in
            let callback = try #require(repeating)
            try fanout.enqueueMicrotask(callback)
            try fanout.enqueueMicrotask(callback)
            return .undefined
        }
        repeating = try fanout.callback(
            from: fanout.evaluate("function repeat() { enqueueTwice(); } repeat")
        )
        try fanout.enqueueMicrotask(try #require(repeating))
        let overflow = try fanout.performMicrotaskCheckpoint()
        #expect(overflow.uncaughtErrors == [.budgetExceeded("maximumQueuedJobs reached")])
        #expect(overflow.pendingJobs == 2)

        let pending = JSContext(limits: .init(maximumQueuedJobs: 1))
        _ = try pending.evaluate(
            "var release; var pending = new Promise(resolve => release = resolve); pending.then(() => {});"
        )
        #expect(throws: JSError.budgetExceeded("maximumQueuedJobs reached")) {
            try pending.evaluate("pending.then(() => {})")
        }
        #expect(throws: JSError.budgetExceeded("maximumQueuedJobs reached")) {
            try pending.observePromise(pending.evaluate("pending")) { _ in }
        }

        _ = try pending.evaluate(
            "async function* wait() { await new Promise(() => {}) } var it = wait(); it.next()"
        )
        #expect(throws: JSError.budgetExceeded("maximumQueuedJobs reached")) {
            try pending.evaluate("it.next()")
        }

        let resolvedThenExhausted = JSContext(
            limits: .init(maximumSteps: 64, maximumQueuedJobs: 4, maximumJobsPerCheckpoint: 4)
        )
        _ = try resolvedThenExhausted.evaluate(
            """
            var result = '';
            new Promise(resolve => resolve({ then(resolve) { resolve('settled'); while (true) {} } }))
                .then(value => { result = value; });
            """
        )
        let exhausted = try resolvedThenExhausted.performMicrotaskCheckpoint()
        #expect(exhausted.uncaughtErrors == [.budgetExceeded("maximumSteps reached")])
        #expect(exhausted.pendingJobs == 1)
        _ = try resolvedThenExhausted.performMicrotaskCheckpoint()
        #expect(try resolvedThenExhausted.evaluate("result").description == "settled")

        let hardFailure = JSContext()
        hardFailure.setHostFunction("failAfterResolve") { _ in throw JSError.host("bridge") }
        _ = try hardFailure.evaluate(
            """
            var result = '';
            new Promise(resolve => resolve({ then(resolve) { resolve('settled'); failAfterResolve(); } }))
                .then(value => { result = value; });
            """
        )
        let propagated = try hardFailure.performMicrotaskCheckpoint()
        #expect(propagated.uncaughtErrors == [.host("bridge")])
        #expect(try hardFailure.evaluate("result").description == "settled")
    }

    @Test func hostReleasesCanFinishOnDifferentThreads() throws {
        // Document jobs can drain their autorelease pools on different threads.
        // Only drop disjoint groups here. All script work stays on one thread.
        final class Batch: @unchecked Sendable {
            var values: [JSValue] = []
        }
        let context = JSContext()
        defer { context.invalidate() }
        let batches = (0..<4).map { _ in Batch() }
        for _ in 0..<256 {
            for batch in batches { batch.values.append(try context.makeArray([])) }
        }
        let kept = try context.evaluate("({ label: 'live' })")
        // Released host objects stay pinned only until the next script-thread
        // compaction/collection observes that the realm holds the sole reference.
        for batch in batches { batch.values.append(try context.evaluate("({ items: [] })")) }
        weak var released: JSObject?
        if case .object(let object) = batches.last?.values.last { released = object }
        #expect(released != nil)
        DispatchQueue.concurrentPerform(iterations: batches.count) { index in
            batches[index].values.removeAll()
        }
        context.collectCycles()
        #expect(released == nil)
        #expect(try context.property("label", of: kept).description == "live")
    }

    @Test("invalidating a context discards queued callbacks before releasing its realm")
    func invalidatedContextDiscardsQueuedJobs() throws {
        let context = JSContext()
        weak var payload: JSObject?
        do {
            let object = JSObject()
            payload = object
            context.setGlobal("payload", value: .object(object))
            let callback = try context.callback(
                from: context.evaluate(
                    "Array.prototype.extra = payload; function retainPayload() { return payload; } retainPayload"
                )
            )
            try context.enqueueMicrotask(callback)
        }
        context.invalidate()
        #expect(payload == nil)
        #expect(throws: JSError.self) { try context.performMicrotaskCheckpoint() }
    }

    @Test(
        "a cycle pass frees unreachable cycles while the context stays in use",
        arguments: [
            "const node = {}; node.self = node; return node",
            "const list = [1, 2]; list.push({ list }); return list",
            "const list = [1, 2]; list[0] = list; return list",
            "const owner = {}; Object.defineProperty(owner, 'set', { set() { return owner } }); return owner",
            "const owner = {}; owner[Symbol()] = owner; return owner",
            "const read = () => 1; read.self = read; return read",
            "class Node { static self = this } return Node",
            "const base = {}; base.instance = Object.create(base); return base",
            "const base = {}; base.instance = Object.create(base); return base.instance",
            "const key = {}, map = new WeakMap(); map.set(key, [key, map]); map.key = key; return key",
            "const owner = { method() { return super.toString() } }; return owner",
            "const owner = {}; (function (value) { owner.arguments = arguments; return () => value })(owner); return owner",
            "function counter() { return counter.calls++ } counter.calls = 0; return counter",
            "class Pair { #twin = this; index = new Map([[this, new Set([this])]]) } return new Pair",
            "const key = {}; key.cache = new WeakMap([[key, key]]); return key",
            "const owner = {}; owner.map = new Map(new Map([[1, owner]])); return owner",
            "const owner = {}; owner.map = new Map([[1, 2]]); owner.map.set(1, owner); return owner",
            "const owner = {}; owner.set = new Set().union(new Set([owner])); return owner",
            "const target = {}; target.proxy = new Proxy(target, {}); return target",
            "const owner = {}; owner.values = [owner].values(); return owner",
            "const bytes = new Uint8Array(4); bytes.buffer.view = bytes; return bytes",
            "const buffer = new ArrayBuffer(8); buffer.reader = new DataView(buffer); return buffer",
            "function* read(item) { yield item } const item = {}; item.it = read(item); return item",
            "function* read(item) { yield 1; return item } const item = {}; item.it = read(item); item.it.next(); return item",
            "function* read(item) { return item + (yield) } const item = {}; item.it = read(item); item.it.next(); return item",
            "function* read(item) { for (const entry of [item]) yield } const item = {}; item.it = read(item); item.it.next(); return item",
            "function* read(item) { yield* [item] } const item = {}; item.it = read(item); item.it.next(); return item",
            "function* inner(item) { yield item } function* outer(item) { yield* inner(item) } const item = {}; item.it = outer(item); item.it.next(); return item",
            "async function* read(item) { yield* [item.never] } const item = { never: new Promise(() => {}) }; item.it = read(item); item.it.next(); return item",
            "async function* wait() { await item.block } const item = { block: new Promise(() => {}) }; item.it = wait(); item.it.next(); item.it.next(item); return item",
            "const owner = {}; owner.settled = Promise.resolve(owner); return owner",
            "const owner = {}; const p = new Promise(() => {}); p.then(() => owner); owner.p = p; return owner",
            "const owner = {}; owner.get = (function () { return owner }).bind(owner); return owner",
            "const owner = {}; (function () { owner.arguments = arguments })(owner); return owner",
            "const owner = {}; owner.get = (function () {}).bind(null, 1, owner); return owner",
            "const owner = () => 1; owner.bound = owner.bind(); return owner",
            "const owner = {}; owner.pair = Proxy.revocable(owner, {}); return owner",
            "const owner = {}; new Promise(resolve => { owner.resolve = resolve }).owner = owner; return owner",
            "const owner = {}; owner.source = new Promise(() => {}); owner.source.finally(() => owner); return owner",
            "const owner = {}; owner.source = new Promise(() => {}); Promise.all([owner.source]).owner = owner; return owner",
            "const owner = {}; owner.source = new Promise(() => {}); Promise.any([owner.source]).owner = owner; return owner",
            "globalThis.registry ??= new WeakMap(); const key = {}; registry.set(key, { key }); return key",
            "globalThis.registry ??= new WeakMap(); const key = {}; const next = { key }; registry.set(key, { next }); registry.set(next, key); return key",
            "const node = {}; node.self = node; node.ref = new WeakRef(node); return node",
            "const owner = {}; Object.defineProperty(owner, 'pair', { get() { return owner }, set() { owner.x = 1 } }); return owner",
            "const owner = { a: 1 }; owner.self = owner; delete owner.a; return owner",
            "const reg = new FinalizationRegistry(() => reg); const target = {}; reg.register(target, { reg }, target); return reg",
            "globalThis.finalizers ??= new FinalizationRegistry(Function()); const target = {}; target.self = target; finalizers.register(target, 'held', target); return target",
        ]
    )
    func cyclePassFreesUnreachableCycles(body: String) throws {
        let context = JSContext()
        weak var cyclic: JSObject?
        do {
            guard case .object(let object) = try context.evaluate("(() => { \(body) })()") else {
                Issue.record("expected an object")
                return
            }
            cyclic = object
        }
        #expect(cyclic != nil)
        #expect(context.collectCycles().reclaimed > 0)
        #expect(cyclic == nil)
        #expect(try context.evaluate("[1, 2, 3].map(value => value * 2).join()").description == "2,4,6")
    }

    @Test(
        "releasing a long chain of values does not recurse once per link",
        arguments: [
            "{ next: chain }",
            "[chain]",
            "(link => (delete link.a, link))({ a: 1, next: chain })",
            "(inner => ({ get next() { return inner; } }))(chain)",
            "Object.create(chain)",
            "new Map([[0, chain]])",
            "Promise.resolve(chain)",
            "(function (inner) { return function () { return inner; }; })(chain)",
            "(() => 1).bind(null, chain)",
            "Object.assign(() => 1, { next: chain })",
            "Object.assign(Object.create(chain), { last: i })",
            "new Proxy({}, { next: chain })",
            "(inner => ({ __proto__: inner, method() { return super.value; } }))(chain)",
        ]
    )
    func releasingLongChainsStaysShallow(link: String) throws {
        let context = JSContext()
        // Far past what a thread stack holds when each link nests a native release.
        try context.evaluate("var chain = null; for (let i = 0; i < 50000; i++) chain = \(link);")
        try context.evaluate("chain = null;")
        #expect(try context.evaluate("[1, 2, 3].map(value => value * 2).join()").description == "2,4,6")
    }

    @Test(
        "a cycle pass during a call of a bound function leaves its receiver and arguments intact",
        arguments: [
            "bound(collect(), 'end')",
            "bound.call(collect(), 'middle', 'end')",
            "bound.apply(null, [collect(), 'end'])",
            "Reflect.apply(bound, null, [collect(), 'end'])",
            "bound(...[collect(), 'end'])",
            "bound((bound = null, collect()), 'end')",
            "bound.bind(null, 'middle')(collect())",
        ]
    )
    func cyclePassDuringBoundCall(call: String) throws {
        let context = JSContext()
        let collect = JSNativeFunction(hostFunction: "collect", length: 0) { [unowned context] _ in
            let interpreter = context.interpreter
            interpreter.realm.collectCycles(in: interpreter, cache: nil)
            return .string("middle")
        }
        context.setGlobal("collect", value: .object(collect))
        let result = try context.evaluate(
            """
            (() => {
                const make = (label) => { const made = { label }; made.self = made; return made; };
                const target = function (first, middle) { return this.self.label + first.self.label + middle; };
                let bound = target.bind(make('this'), make('first'));
                return \(call);
            })()
            """
        )
        #expect(result.description == "thisfirstmiddle")
    }

    @Test("a bound function constructs what the end of its chain constructs")
    func constructingBoundChains() throws {
        let context = JSContext()
        try context.evaluate(
            """
            function bindOften(target, links) {
                for (let link = 0; link < links; link++) {
                    target = target.bind(null);
                    Object.defineProperty(target, 'name', { value: '' });
                }
                return target;
            }
            function attempt(action) { try { return action(); } catch (error) { return error.name; } }
            function Pair(...values) { this.text = values.join(); this.target = new.target; }
            """
        )
        let short = try context.evaluate(
            """
            const Bound = bindOften(Pair.bind(null, 1), 3).bind(null, 2), pair = new Bound(3);
            [
                pair.text, pair.target === Pair, pair instanceof Bound, Reflect.construct(Bound, [], Map).target === Map,
                ...[() => 1, { method() {} }.method, async function () {}, Math.max].map((target) =>
                    attempt(() => new (bindOften(target, 3))())),
            ].join()
            """
        )
        #expect(short.description == "1,2,3,true,true,true" + String(repeating: ",TypeError", count: 4))
        // Far past what a thread stack holds when each link nests a native call.
        let long = try context.evaluate(
            """
            const Long = bindOften(Pair, 50000);
            [
                typeof Reflect.construct(Pair, [], Long),
                ['object', 'RangeError'].includes(attempt(() => typeof new Long())),
                attempt(() => Reflect.construct(Pair, [], bindOften(() => 1, 50000))),
            ].join()
            """
        )
        #expect(long.description == "object,true,TypeError")
    }

    @Test("values of an invalidated context lose their properties and stay the kind of object they were")
    func valuesOfInvalidatedContext() throws {
        let closed = JSContext()
        let values = try closed.evaluate(
            "[[1, 2, , 4], [], /b+/gi, new Date(5), new RangeError('out')].map(value => (value.own = {}, value))"
        )
        let kept = try (0..<5).map { try closed.property(String($0), of: values) }
        closed.invalidate()
        let context = JSContext()
        for (index, value) in kept.enumerated() { context.setGlobal("value\(index)", value: value) }
        let result = try context.evaluate(
            """
            [
                value0.length, 0 in value0, value1.length, RegExp.prototype.exec.call(value2, 'aBb')[0],
                Date.prototype.getTime.call(value3), Error.isError(value4),
                [value0, value1, value2, value3, value4].some(value => 'own' in value),
            ].join()
            """
        )
        #expect(result.description == "4,false,0,Bb,5,true,false")
    }

    @Test("live property callbacks release every link when their owning object goes away")
    func releasesLivePropertyChains() {
        var head: JSObject? = JSObject()
        weak let tail = head
        for _ in 0..<50_000 {
            let link = JSObject()
            link.defineLiveProperties(keys: { ["item"] }, value: { [head] _ in head.map(JSValue.object) })
            head = link
        }
        #expect(tail != nil)
        head = nil
        #expect(tail == nil)
    }

    @Test("a live generator keeps its locals across collection and releases delivered values")
    func cyclePassKeepsGeneratorLocals() throws {
        let context = JSContext()
        try context.evaluate(
            """
            function* read(input) {
                const local = input;
                return [local].concat(yield { label: 'yielded' })[0];
            }
            var stream = read({ label: 'held' });
            """
        )
        context.collectCycles()
        for label in ["yielded", "held"] {
            weak var delivered: JSObject?
            do {
                guard case .object(let value) = try context.evaluate("stream.next().value") else {
                    Issue.record("expected an object")
                    return
                }
                #expect(try context.property("label", of: .object(value)).description == label)
                delivered = value
            }
            context.collectCycles()
            #expect(delivered == nil)
        }
        #expect(try context.evaluate("stream.next().done").description == "true")
    }

    @Test(
        "a cycle pass frees an async body suspended forever with the values it waits to use",
        arguments: [
            "await never",
            "local + await never",
            "local.call(local, await never)",
            "local?.call(local, await never)",
            "[local, await never]",
            "({ local, [await never]: 1 })",
            "switch (local) { case await never: break }",
            "`${local}${await never}`",
            "local[await never]",
            "local?.[await never]",
            "local.value = await never",
            "let total = local; total += await never",
            "(local, await never)",
            "(await never) ? local : local",
            "const pair = [local], next = await never",
            "const [{ [await never]: item }] = [local]",
            "[local.item = await never] = [undefined]",
            "label: while (true) { if (await never) break label }",
            "do {} while (await never)",
            "for (const item of [local]) await item.never",
            "for await (const item of [never]) {}",
            "for await (const item of { [Symbol.asyncIterator]() { return this }, next() { return never } }) {}",
            "for (const key in local) { const [item = await never] = [] }",
            "for (const item of await never) {}",
            "for (let item = local; ; ) await never",
            "for (let item = local; await never; ) {}",
            "for (let item = local; ; await never) {}",
            "try { return local } finally { await never }",
            "try { throw local } finally { await never }",
            "try { throw local } catch (error) { await error.never }",
            "await (async item => { await item.never })(local)",
            "const own = local, block = new Promise(() => {}); await block; own",
        ]
    )
    func cyclePassFreesSuspendedAsyncBody(statement: String) throws {
        let context = JSContext()
        weak var cyclic: JSObject?
        do {
            let result = try context.evaluate(
                """
                (() => {
                    const never = new Promise(() => {}), local = { never };
                    (async () => { \(statement) })();
                    return local;
                })()
                """
            )
            guard case .object(let object) = result else {
                Issue.record("expected an object")
                return
            }
            cyclic = object
        }
        #expect(cyclic != nil)
        context.collectCycles()
        #expect(cyclic == nil)
    }

    @Test(
        "a cycle pass frees a stopped generator with everything that it holds",
        arguments: [
            "yield", "local + (yield)", "local.call(local, yield)", "[local, yield]", "yield* [local, local]",
            "yield* (function* () { const inner = local; yield; return inner; })()",
            "for (const item of [local, local]) yield item", "try { throw local } finally { yield }",
            "try { throw local } catch (error) { let own = () => error; yield own }",
            "try { null.x } finally { local.pending = local; yield }", "class A { static [yield] = local }",
        ]
    )
    func cyclePassFreesStoppedGenerator(statement: String) throws {
        let context = JSContext()
        for steps in ["", "local.generator.next();"] {
            weak var cyclic: JSObject?
            do {
                let result = try context.evaluate(
                    """
                    (() => {
                        const local = {};
                        local.generator = (function* (parameter) { \(statement) })(local);
                        \(steps)
                        return local;
                    })()
                    """
                )
                guard case .object(let object) = result else {
                    Issue.record("expected an object")
                    return
                }
                cyclic = object
            }
            #expect(cyclic != nil)
            context.collectCycles()
            #expect(cyclic == nil)
        }
    }

    @Test(
        "a cycle pass frees a stopped async generator with its body and its requests",
        arguments: [
            "yield; await never",
            "yield; yield* { [Symbol.asyncIterator]() { return this }, next: () => never }",
            "yield; yield* [local, never]", "yield; for await (const item of [never, local]);",
            "yield; await using held = { value: local, [Symbol.asyncDispose]: () => never };",
            "yield; yield; yield", "try { yield; throw local } finally { await never }",
            "yield; return never",
        ]
    )
    func cyclePassFreesStoppedAsyncGenerator(statement: String) throws {
        let context = JSContext()
        weak var cyclic: JSObject?
        do {
            let result = try context.evaluate(
                """
                (() => {
                    const never = new Promise(() => {}), local = { never };
                    local.generator = (async function* (parameter) { \(statement) })(local);
                    local.first = local.generator.next();
                    local.second = local.generator.next({ local });
                    local.third = local.generator.return({ local });
                    return local;
                })()
                """
            )
            guard case .object(let object) = result else {
                Issue.record("expected an object")
                return
            }
            cyclic = object
        }
        try context.performMicrotaskCheckpoint()
        #expect(cyclic != nil)
        context.collectCycles()
        #expect(cyclic == nil)
    }

    @Test("a cycle pass leaves what running and stopped generators hold")
    func cyclePassKeepsNestedGenerators() throws {
        let context = JSContext()
        let collect = context.interpreter.makeBuiltin("collect", 0) { interpreter, _, _, _ in
            _ = interpreter.realm.collectCycles(in: interpreter, cache: nil)
            return .undefined
        }
        context.setGlobal("collect", value: .object(collect))
        let result = try context.evaluate(
            """
            (() => {
                const log = [];
                function* inner(tag) {
                    const own = { tag };
                    own.self = own;
                    try {
                        collect();
                        for (const item of [{ n: 1 }, { n: 2 }]) { collect(); yield own.self.tag + item.n; collect(); }
                    } finally { collect(); log.push(own.self.tag); }
                }
                function* outer() {
                    const kept = [{ tag: 'k' }];
                    kept.push(kept);
                    yield* inner('a');
                    collect();
                    for (const item of inner('b')) { collect(); yield item + kept[1][0].tag; }
                }
                const stream = outer();
                for (const item of stream) { collect(); log.push(item); if (item === 'b1k') break; }
                return log.join();
            })()
            """
        )
        #expect(result.description == "a1,a2,a,b1k,b")
    }

    @Test("a pending key keeps its source only until destructuring completes")
    func cyclePassReleasesBoundSource() throws {
        let context = JSContext()
        let gate = try context.makePromise()
        context.setGlobal("gate", value: gate.value)
        weak var held: JSObject?
        do {
            guard case .object(let source) = try context.evaluate("var input = { n: 7 }; input") else {
                Issue.record("expected an object")
                return
            }
            held = source
            try context.evaluate(
                """
                var result, wait = new Promise(() => {});
                (async () => {
                    const { [await gate]: value } = input;
                    result = value;
                    await wait;
                })();
                input = undefined;
                """
            )
        }
        context.collectCycles()
        #expect(held != nil)
        try context.resolve(gate, with: .string("n"))
        try context.performMicrotaskCheckpoint()
        #expect(try context.evaluate("result").description == "7")
        context.collectCycles()
        #expect(held == nil)
    }

    @Test("a suspended async body resumes with everything it holds after each cycle pass")
    func cyclePassKeepsSuspendedAsyncBody() throws {
        let context = JSContext()
        let gates = try (0..<5).map { _ in try context.makePromise() }
        context.setGlobal("gates", value: try context.makeArray(gates.map(\.value)))
        try context.evaluate(
            """
            var log = [];
            (async () => {
                const local = { label: 'local' };
                for (const item of [{ label: 'first' }, { label: 'second' }]) {
                    for (let index = { count: 0 }; index.count < 1; index.count++) {
                        try {
                            log.push([local.label, item.label].concat({ label: 'held' }.label + (await gates.shift()).label).join());
                        } finally {
                            log.push(String(index.count) + (await gates.shift()).label);
                        }
                    }
                }
                try { return { label: 'returned' } } finally {
                    const pair = { first: { label: 'last' }, second: await gates.shift() };
                    log.push(pair.first.label + pair.second.label);
                }
            })().then(value => log.push(value.label));
            """
        )
        for (index, gate) in gates.enumerated() {
            context.collectCycles()
            try context.resolve(gate, with: context.evaluate("({ label: ' gate \(index)' })"))
            try context.performMicrotaskCheckpoint()
        }
        #expect(
            try context.evaluate("log.join('|')").description
                == "local,first,held gate 0|0 gate 1|local,second,held gate 2|0 gate 3|last gate 4|returned"
        )
    }

    @Test("a stopped async generator keeps its queue of requests over each cycle pass")
    func cyclePassKeepsAsyncGenerator() throws {
        let context = JSContext()
        let gates = try (0..<3).map { _ in try context.makePromise() }
        context.setGlobal("gates", value: try context.makeArray(gates.map(\.value)))
        try context.evaluate(
            """
            var log = [];
            (() => {
                const note = async request => { const { value, done } = await request; log.push(value.label + done); };
                const stream = (async function* () {
                    const local = { label: 'local' };
                    try { yield await gates[0]; } finally { log.push((await gates[1]).label); yield local; }
                })();
                note(stream.next({}));
                note(stream.return({ label: 'returned' }));
                note(stream.next({}));
                note(stream.return({ then: resolve => gates[2].then(resolve) }));
            })();
            """
        )
        for (index, gate) in gates.enumerated() {
            context.collectCycles()
            try context.resolve(gate, with: context.evaluate("({ label: 'gate \(index)' })"))
            try context.performMicrotaskCheckpoint()
        }
        #expect(
            try context.evaluate("log.join()").description
                == "gate 0false,gate 1,localfalse,returnedtrue,gate 2true"
        )
    }

    @Test("a cycle pass drops a primitive WeakMap value with its unreachable key")
    func cyclePassDropsWeakMapPrimitive() throws {
        let context = JSContext()
        weak var value: JSSymbol?
        do {
            let result = try context.evaluate(
                """
                var registry = new WeakMap();
                (() => {
                    const key = {}, value = Symbol();
                    key.self = key;
                    registry.set(key, value);
                    return value;
                })()
                """
            )
            guard case .symbol(let symbol) = result else {
                Issue.record("expected a symbol")
                return
            }
            value = symbol
        }
        #expect(value != nil)
        context.collectCycles()
        #expect(value == nil)
    }

    @Test("a single cycle pass frees a module's closures and self-referential metadata")
    func cyclePassReclaimsModuleMetadata() throws {
        let context = JSContext()
        weak var retained: JSObject?
        do {
            let metadata = JSObject(prototype: nil)
            metadata["self"] = .object(metadata)
            retained = metadata
            try context.evaluateModule(
                "const read = () => import.meta; read.self = read",
                sourceName: "entry.js",
                importMeta: metadata
            )
        }
        #expect(retained != nil)
        context.collectCycles()
        #expect(retained == nil)
    }

    @Test("a cycle pass keeps everything the global object, the host and queued jobs still hold")
    func cyclePassKeepsReachableValues() throws {
        let context = JSContext()
        try context.evaluate("var kept = { name: 'global' }; kept.self = kept; var log = []")

        // Only one view is rooted. Its buffer keeps the other view and the shared bytes alive.
        try context.evaluate(
            """
            const bytes = new Uint8Array(4);
            bytes.buffer.reader = new DataView(bytes.buffer);
            bytes[2] = 17;
            """
        )

        // The host holds only the function. Its scope and the cycle through it must stay intact.
        let callback = try context.callback(
            from: context.evaluate(
                "(() => { const state = { count: 0 }; state.bump = () => ++state.count; return state.bump })()"
            )
        )
        let returned = try context.evaluate(
            "(() => { const ring = { label: 'returned' }; ring.self = ring; return ring })()"
        )

        // The host array and the script array start out sharing storage.
        let shared: [JSValue] = try [context.evaluate("({ label: 'shared' })")]
        context.setGlobal("holder", value: try context.makeArray(shared))
        try context.evaluate("holder.self = holder; holder = undefined")

        let queued = try context.callback(
            from: context.evaluate("(function (entry) { log.push(entry.label) })")
        )
        try context.enqueueMicrotask(queued, arguments: [context.evaluate("({ label: 'job' })")])
        try context.evaluate(
            "Promise.resolve({ label: 'reaction' }).then(entry => { log.push(entry.label) })"
        )
        // The host holds only a resolving function and a bound function.
        let settle = try context.callback(
            from: context.evaluate(
                """
                (() => {
                    let settle;
                    new Promise(resolve => { settle = resolve }).then(entry => { log.push(entry) });
                    return settle;
                })()
                """
            )
        )
        let bound = try context.callback(
            from: context.evaluate(
                "((entry, suffix) => entry.label + suffix).bind(null, { label: 'bound' }, '!')"
            )
        )
        try context.evaluate(
            """
            var registry = new WeakMap(), first = {};
            (() => {
                const second = {}, nested = new WeakMap();
                registry.set(first, { second });
                registry.set(second, { nested });
                nested.set(first, { label: 'entry' });
            })()
            """
        )
        let pending = try context.makePromise()
        context.setGlobal("pending", value: pending.value)
        try context.evaluate("pending.then(entry => { log.push(entry.label) }); pending = undefined")

        #expect(context.collectCycles().reclaimed > 0)

        #expect(try context.evaluate("kept.self.name").description == "global")
        #expect(try context.evaluate("bytes.buffer.reader.getUint8(2)").description == "17")
        #expect(try context.invoke(callback).description == "1")
        #expect(try context.invoke(callback).description == "2")
        let ring = try context.property("self", of: returned)
        #expect(try context.property("label", of: ring).description == "returned")
        #expect(try context.property("label", of: shared[0]).description == "shared")
        #expect(try context.invoke(bound).description == "bound!")
        let entry = try context.evaluate("registry.get(registry.get(first).second).nested.get(first).label")
        #expect(entry.description == "entry")
        try context.invoke(settle, arguments: [.string("settled")])
        try context.resolve(pending, with: context.evaluate("({ label: 'host promise' })"))
        try context.performMicrotaskCheckpoint()
        #expect(try context.evaluate("log.join()").description == "job,reaction,settled,host promise")
    }

    /// Keeps objects for a host, and the contexts that scripts refer to through a `Hold`.
    private final class HostCache: JSHostObjectCache {
        final class Hold: JSReferenceHolder {
            func visitReferences(_ graph: inout JSReferenceGraph) {}
        }

        var objects: [JSObject] = []
        var held: [JSHeldRealm] = []

        func visitCachedObjects(_ graph: inout JSReferenceGraph) {
            for object in objects { graph.visitCached(object) }
        }
        func removeCachedObject(_ object: JSObject) { objects.removeAll { $0 === object } }
        func heldRealms() -> [JSHeldRealm] { held }
    }

    @Test("a host cache keeps an object without references only while scripts can reach it")
    func cyclePassEvictsPlainCachedObjects() throws {
        let context = JSContext()
        let cache = HostCache()
        context.hostObjectCache = cache
        weak var cached: JSObject?
        try autoreleasepool {
            guard case .object(let object) = try context.evaluate("var plain = { a: 1 }; plain") else {
                Issue.record("expected an object")
                return
            }
            cached = object
            cache.objects = [object]
        }
        autoreleasepool { _ = context.collectCycles() }
        #expect(cached != nil && cache.objects.count == 1)
        try context.evaluate("plain = Object.create(plain); plain.b = 2")
        autoreleasepool { _ = context.collectCycles() }
        #expect(cached != nil && cache.objects.count == 1)
        #expect(try context.evaluate("plain.a + plain.b").description == "3")
        try context.evaluate("plain = null")
        autoreleasepool { _ = context.collectCycles() }
        #expect(cached == nil && cache.objects.isEmpty)
    }

    @Test("what the host holds in another realm is a root only while a script can reach that realm")
    func cyclePassDependsOnHold() throws {
        let context = JSContext()
        let other = JSContext()
        let caches = (HostCache(), HostCache())
        context.hostObjectCache = caches.0
        other.hostObjectCache = caches.1
        var closed = false
        weak var kept: JSObject?
        try autoreleasepool {
            let hold = HostCache.Hold()
            let view = context.makeHostObject(prototype: context.interpreter.objectPrototype)
            view.hostState = hold
            view["self"] = .object(view)
            context.setGlobal("view", value: .object(view))
            caches.0.held = [JSHeldRealm(context: other, hold: hold) { closed = true }]
            guard case .object(let base) = try context.evaluate("(() => { const o = {}; return o.o = o })()"),
                case .object(let plain) = try other.evaluate("({ a: 1 })")
            else {
                Issue.record("expected objects")
                return
            }
            // The object of the other realm holds nothing but its prototype.
            plain.prototype = base
            caches.1.objects = [plain]
            kept = base
        }
        // Another reference of the host, besides the one that the cache reports.
        let plain = try #require(caches.1.objects.first)
        autoreleasepool { _ = context.collectCycles() }
        #expect(!closed)
        #expect(kept?["o"] != nil)
        try context.evaluate("view = null")
        autoreleasepool { _ = context.collectCycles() }
        #expect(closed)
        #expect(kept?["o"] == nil)
        // The host closes the realm, which stays whole until then.
        #expect(plain["a"]?.description == "1")
        #expect(caches.1.objects.count == 1)
    }

    /// What the host does when script lets go of one of its objects.
    enum ReleaseAction: CaseIterable { case collect, invalidate, evaluate }

    @Test(
        "the host can enter or close a context while script values are released",
        arguments: ReleaseAction.allCases,
        [
            // The host object is the last reference that a turn, a cycle or the context lets go of.
            "make(10); host(); make(10)",
            "make(10); const value = { host: host() }; value.self = value",
            "make(10); kept.host = host()",
        ]
    )
    func releaseEntersContext(action: ReleaseAction, body: String) throws {
        final class Owner {
            let release: () -> Void
            init(_ release: @escaping () -> Void) { self.release = release }
            deinit { release() }
        }
        weak var realm: JSRealm?
        weak var survivor: JSObject?
        var releases = 0
        try autoreleasepool {
            let context = JSContext()
            realm = context.interpreter.realm
            context.setHostFunction("host") { [unowned context] _ in
                let object = JSObject()
                object.hostState = Owner {
                    releases += 1
                    switch action {
                    case .collect: context.collectCycles()
                    case .invalidate: context.invalidate()
                    case .evaluate: _ = try? context.evaluate("make(200)")
                    }
                }
                return .object(object)
            }
            guard
                case .object(let kept) = try context.evaluate(
                    """
                    var kept = { count: 0 };
                    kept.self = kept;
                    function make(count) {
                        for (let i = 0; i < count; i++) {
                            const value = { child: { i } };
                            value.child.parent = value;
                            kept[kept.count++] = value;
                        }
                    }
                    kept
                    """
                )
            else {
                Issue.record("expected an object")
                return
            }
            survivor = kept
            try context.evaluate("(() => { \(body) })()")
            context.collectCycles()
            if action != .invalidate {
                let intact = "Array.from(kept, (value, i) => value.child.parent === value).every(Boolean)"
                try context.evaluate("kept.length = kept.count")
                #expect(try context.evaluate(intact).description == "true")
            }
            context.invalidate()
        }
        #expect(releases == 1)
        #expect(realm == nil)
        #expect(survivor == nil)
    }

    @Test("a long-lived context frees cycles by itself as allocations accumulate")
    func cyclesAreFreedWithoutHostRequest() throws {
        let context = JSContext()
        weak var cyclic: JSObject?
        do {
            let node = try context.evaluate("(() => { const node = {}; node.self = node; return node })()")
            guard case .object(let object) = node else {
                Issue.record("expected an object")
                return
            }
            cyclic = object
        }
        try context.evaluate("var survivor = { self: null }; survivor.self = survivor")
        #expect(cyclic != nil)
        for _ in 0..<4 {
            try context.evaluate(
                "for (let index = 0; index < 5000; index++) { const node = { index }; node.self = node }"
            )
        }
        #expect(cyclic == nil)
        #expect(try context.evaluate("survivor.self === survivor").description == "true")
    }

    @Test("a long script releases dead cycles while retaining active callers and kept objects")
    func cyclePassDuringEvaluation() throws {
        let context = JSContext()
        weak var observed: JSObject?
        context.setHostFunction("observe") { values in
            if case .object(let object) = values.first { observed = object }
            return .undefined
        }
        context.setHostFunction("isReleased") { _ in .boolean(observed == nil) }
        let result = try context.evaluate(
            """
            function make(value) {
                const read = () => value;
                read.self = read;
                return read;
            }
            function work() {
                observe(make(-1));
                const before = isReleased();
                for (let i = 0; i < 20000; ++i) make(i);
                return [before, isReleased()];
            }
            function outer() {
                const read = make(37);
                const ref = new WeakRef(make(5));
                const result = work();
                const kept = ref.deref();
                observe(kept);
                return [...result, read() + kept()].join();
            }
            outer()
            """
        )
        #expect(result.description == "false,true,42")
        #expect(observed == nil, "The turn is over, so the kept object is collectible again")
    }

    @Test("reused call scopes, numeric switches, string classes, and stack frames keep exact semantics")
    func hotPathSemanticBoundaries() throws {
        let context = JSContext()

        // Direct eval bindings must not leak across invocations, while let/const TDZ resets on every call.
        #expect(
            try context.evaluate(
                """
                function withEval(create) {
                    if (create) eval('var ephemeral = 9');
                    return typeof ephemeral;
                }
                function withTDZ(readEarly) {
                    if (readEarly) {
                        try { return value; } catch (e) { return e.name; }
                    }
                    let value = 4;
                    return value;
                }
                [withEval(true), withEval(false), withTDZ(false), withTDZ(true)].join();
                """
            ).description == "number,undefined,4,ReferenceError"
        )

        // Numeric switch dispatch handles -0, NaN, type inequality, duplicate labels, and fallthrough.
        #expect(
            try context.evaluate(
                """
                function dispatch(value) {
                    let out = '';
                    switch (value) {
                        case 0: out += 'zero'; break;
                        case 1: out += 'first';
                        case 2: out += '+two'; break;
                        case 1: out += 'duplicate'; break;
                        default: out += 'default';
                    }
                    return out;
                }
                [dispatch(-0), dispatch(1), dispatch(2), dispatch(NaN), dispatch('1')].join();
                """
            ).description == "zero,first+two,+two,default,default"
        )

        // Returned helper calls must not remain in later exception stack traces.
        let tracked = JSContext()
        tracked.enableSourceTracking()
        #expect(throws: JSError.self) {
            try tracked.evaluate(
                """
                function helperA() { return 1; }
                function helperB() { return helperA(); }
                function outer() {
                    helperB();
                    throw new Error('boom');
                }
                outer();
                """,
                sourceName: "trace.js"
            )
        }
        let frameNames = tracked.takeExceptionDetails()?.frames.compactMap(\.functionName) ?? []
        #expect(frameNames == ["outer"])

        // ASCII, multi-byte Unicode, and unpaired surrogate strings preserve length, indexing, and equality.
        #expect(
            try context.evaluate(
                """
                const ascii = 'abc';
                const combined = ascii + 'é';
                const pair = '\\uD83D' + '\\uDE00';
                const lone = '\\uD800';
                [
                    ascii.length,
                    ascii.charCodeAt(2),
                    combined.length,
                    combined.charCodeAt(3),
                    combined === 'abcé',
                    pair.length,
                    pair === '😀',
                    lone.length,
                    lone.charCodeAt(0) === 0xD800,
                ].join();
                """
            ).description == "3,99,4,233,true,2,true,1,true"
        )

        // Fast dense array lookup and call paths fall back cleanly for Proxies and sparse holes.
        #expect(
            try context.evaluate(
                """
                const ops = [x => x + 1, x => x * 2];
                const wrapped = new Proxy(ops, {
                    get(target, prop, receiver) {
                        if (prop === '0') return x => x + 10;
                        return Reflect.get(target, prop, receiver);
                    }
                });
                const sparse = [1, 2, 3];
                delete sparse[1];
                [ops[0](3), ops[1](3), wrapped[0](3), sparse[1] === undefined, (-2) ** 3].join();
                """
            ).description == "4,6,13,true,-8"
        )

        // Direct 3/4-arg calls, member inline cache invalidation, and typed-array element fast paths.
        #expect(
            try context.evaluate(
                """
                function Box(x, y, z) { this.x = x; this.y = y; this.z = z; }
                Box.prototype.mix = function (a, b, c) { return this.x * a + this.y * b + this.z * c; };
                function pack4(a, b, c, d) { return (a || 0) + (b || 0) * 10 + (c || 0) * 100 + (d || 0) * 1000; }
                const first = new Box(1, 2, 3);
                const second = new Box(4, 5, 6);
                const m1 = first.mix(1, 2, 3);
                const m2 = second.mix(1, 2, 3);
                first.x = 10;
                const m3 = first.mix(1, 0, 0);
                const m4 = second.mix(1, 0, 0);
                Box.prototype.mix = function (a, b, c) { return a + b + c; };
                const m5 = first.mix(1, 2, 3);
                const altProto = { mix(a, b, c) { return 99 + a + b + c; } };
                Object.setPrototypeOf(second, altProto);
                const m6 = second.mix(1, 0, 0);
                // Reading a prototype property in a loop must observe Object.setPrototypeOf and mutations on the new prototype.
                const protoA = { label: 'a' };
                const protoB = { label: 'b' };
                const holder = Object.create(protoA);
                function readLabel(target) { return target.label; }
                let protoReads = '';
                for (let idx = 0; idx < 4; idx++) {
                    if (idx === 2) Object.setPrototypeOf(holder, protoB);
                    if (idx === 3) protoB.label = 'c';
                    protoReads += readLabel(holder);
                }
                Object.defineProperty(first, 'x', { get() { return 77; }, configurable: true });
                const g1 = first.x;
                const shadow = Object.create({ tag: 'proto' });
                const s1 = shadow.tag;
                shadow.tag = 'own';
                const s2 = shadow.tag;
                delete shadow.tag;
                const s3 = shadow.tag;
                const f32 = new Float32Array(4);
                f32[1] = 2.5;
                const u8 = new Uint8Array(2);
                const assigned = (u8[0] = 300);
                u8[5] = 9;
                [
                    pack4(1, 2, 3, 4),
                    pack4(1, 2, 3),
                    m1, m2, m3, m4, m5, m6, protoReads,
                    g1, s1, s2, s3,
                    f32[1], f32[9] === undefined,
                    assigned, u8[0], u8[5] === undefined,
                ].join();
                """
            ).description == "4321,321,14,32,10,4,6,100,aabc,77,proto,own,proto,2.5,true,300,44,true"
        )

        // Numeric for-loop fast path honors counter/limit mutation, fallback types, labels, and TDZ.
        #expect(
            try context.evaluate(
                """
                let sum = 0;
                let limit = 6;
                for (let i = 0; i < limit; i++) {
                    if (i === 1) limit = 5;
                    if (i === 2) { i += 1; continue; }
                    sum += i;
                }
                let mixed = '';
                for (let k = 0; k < 4; k++) {
                    mixed += k;
                    if (k === 1) k = '2';
                }
                let labeled = 0;
                outerLoop: for (let i = 0; i < 4; i++) {
                    for (let j = 0; j < 4; j++) {
                        if (j === 2) break outerLoop;
                        labeled += 1;
                    }
                }
                let tdzName = '';
                try { for (let z = z; z < 1; z++) {} } catch (e) { tdzName = e.name; }
                [sum, mixed, labeled, tdzName].join();
                """
            ).description == "5,013,2,ReferenceError"
        )

        // Simple destructuring fast paths preserve nullish errors, sparse holes, and iterator hooks.
        #expect(
            try context.evaluate(
                """
                const src = { x: 2, y: 4, z: 6 };
                const { x, y, z } = src;
                const [p0, , p2, p3] = [10, 20, 30];
                let nullErr = '';
                try { const { a } = null; } catch (e) { nullErr = e.name; }
                const holeArr = [1, , 3];
                Object.defineProperty(holeArr, 1, { value: 88 });
                const [h0, h1, h2] = holeArr;
                const custom = [1, 2];
                const origIter = Array.prototype[Symbol.iterator];
                Array.prototype[Symbol.iterator] = function () {
                    let i = 0;
                    return { next: () => i < 2 ? { value: 100 + i++, done: false } : { done: true } };
                };
                const [c0, c1] = custom;
                Array.prototype[Symbol.iterator] = origIter;
                [x + y + z, p0, p2, p3 === undefined, nullErr, h0, h1, h2, c0, c1].join();
                """
            ).description == "12,10,30,true,TypeError,1,88,3,100,101"
        )

        // Global var writes and updates invalidate cached `this.name` reads on the global object.
        #expect(
            try context.evaluate(
                """
                var readGlobal = Function.call(this, 'return this.globalCounter;');
                var gv0 = readGlobal();
                var globalCounter = 4;
                var gv1 = readGlobal();
                globalCounter++;
                var gv2 = readGlobal();
                [gv0 === undefined, gv1, gv2].join();
                """
            ).description == "true,4,5"
        )
        #expect(
            try context.evaluate(
                """
                (() => {
                    let i = 0;
                    const box = { i: 5 };
                    let seen = [];
                    with (box) {
                        for (i = 0; i < 3; i++) seen.push(i);
                    }
                    let evalSeen = [];
                    for (var j = 0; j < 4; j++) {
                        if (j === 1) eval("var j = 2");
                        evalSeen.push(j);
                    }
                    let holeCalls = 0;
                    Object.defineProperty(Array.prototype, 1, {
                        configurable: true,
                        get() { holeCalls++; return 9; }
                    });
                    const [first, ,] = [1, , ];
                    delete Array.prototype[1];
                    return [seen.join(''), i, box.i, evalSeen.join(''), first, holeCalls].join(',');
                })()
                """
            ).description == "012,0,3,023,1,1"
        )
    }

    /// Each case adds a property by assignment. Names over 16 characters use separate storage.
    @Test(
        "adding a property by assignment honors its receiver, prototype chain and earlier lookups",
        arguments: ["tag", "aPropertyNameBeyondPackedStorage"]
    )
    func addingProperties(name: String) throws {
        func run(_ body: String) throws -> String {
            try JSContext().evaluate(
                """
                (function () {
                    const own = (object) => Object.hasOwn(object, '\(name)');
                    const attempt = (action) => { try { action(); return 'ok'; } catch (e) { return e.name; } };
                    \(body.replacing("NAME", with: name))
                })()
                """
            ).description
        }

        let inheritedSetter = try run(
            """
            const calls = [];
            class Base { set NAME(value) { calls.push(this === object, value); } }
            class Derived extends Base {}
            const object = new Derived();
            object.NAME = 1;
            const getterOnly = Object.create({ get NAME() { return 2; } });
            getterOnly.NAME = 3;
            const strict = attempt(() => { 'use strict'; getterOnly.NAME = 3; });
            return [calls, own(object), own(getterOnly), getterOnly.NAME, strict].join();
            """
        )
        #expect(inheritedSetter == "true,1,false,false,2,TypeError")

        let inheritedReadOnly = try run(
            """
            const object = Object.create(Object.create(Object.freeze({ NAME: 1 })));
            object.NAME = 2;
            const strict = attempt(() => { 'use strict'; object.NAME = 2; });
            const writable = Object.create({ NAME: 1 });
            writable.NAME = 2;
            return [own(object), object.NAME, strict, own(writable), writable.NAME].join();
            """
        )
        #expect(inheritedReadOnly == "false,1,TypeError,true,2")

        let fixedReceivers = try run(
            """
            return [Object.freeze({}), Object.seal({}), Object.preventExtensions({})].map((object) => {
                object.NAME = 1;
                return [own(object), attempt(() => { 'use strict'; object.NAME = 1; })];
            }).join();
            """
        )
        #expect(fixedReceivers == "false,TypeError,false,TypeError,false,TypeError")

        let proxyOnChain = try run(
            """
            const calls = [];
            const proxy = new Proxy({}, {
                set(target, key, value, receiver) {
                    calls.push(key === 'NAME', value, receiver === object);
                    return true;
                }
            });
            const object = Object.create(Object.create(proxy));
            object.NAME = 1;
            return [calls, own(object)].join();
            """
        )
        #expect(proxyOnChain == "true,1,true,false")

        // One call site reads the inherited value, then the property that shadows it.
        // Appending to an array would clear every cached lookup, so collect a string.
        let shadowedAfterLookup = try run(
            """
            class Item { NAME() { return 'inherited'; } }
            const item = new Item();
            const other = new Item();
            let results = '';
            for (let i = 0; i < 4; i++) {
                if (i === 2) item.NAME = () => 'own';
                results += item.NAME() + ',';
            }
            const read = (target) => target.NAME() + ',';
            results += read(other) + read(item) + read(other);
            other.NAME = () => 'other';
            results += read(other) + read(item) + read(new Item());
            return results;
            """
        )
        #expect(
            shadowedAfterLookup
                == "inherited,inherited,own,own,inherited,own,inherited,other,own,inherited,"
        )

        // The middle prototype gains the property after lookups passed through it,
        // then changes it after becoming the holder.
        let prototypeGains = try run(
            """
            const root = { NAME: 'root' };
            const middle = Object.create(root);
            const object = Object.create(middle);
            const missing = Object.create(Object.create(null));
            const read = (target) => target.NAME + ',';
            let results = '';
            for (let i = 0; i < 6; i++) {
                if (i === 2) middle.NAME = 'middle';
                if (i === 4) middle.NAME = 'changed';
                if (i === 5) Object.getPrototypeOf(missing).NAME = 'found';
                results += read(object) + object.NAME + ',' + read(middle) + missing.NAME + ';';
            }
            return results;
            """
        )
        #expect(
            prototypeGains
                == "root,root,root,undefined;root,root,root,undefined;"
                + "middle,middle,middle,undefined;middle,middle,middle,undefined;"
                + "changed,changed,changed,undefined;changed,changed,changed,found;"
        )

        // The same read site follows a replaced prototype, including one that lacks the property.
        let prototypeReplaced = try run(
            """
            const object = Object.create({ NAME: 'first' });
            const next = [{ NAME: 'second' }, Object.create({ NAME: 'distant' }), null];
            let results = '';
            for (let i = 0; i < 8; i++) {
                if (i % 2 === 0 && i > 0) Object.setPrototypeOf(object, next[i / 2 - 1]);
                if (i === 7) object.NAME = 'own';
                results += object.NAME + ',';
            }
            return results;
            """
        )
        #expect(prototypeReplaced == "first,first,second,second,distant,distant,undefined,own,")

        // Deleting the shadowing property reveals the inherited one until it is added again.
        let shadowedAgain = try run(
            """
            const prototype = { NAME: 'inherited' };
            const object = Object.create(prototype);
            let results = '';
            for (let i = 0; i < 10; i++) {
                if (i === 2) object.NAME = 'own';
                if (i === 4) delete object.NAME;
                if (i === 6) object.NAME = 'again';
                if (i === 8) { delete object.NAME; prototype.NAME = 'changed'; }
                results += object.NAME + ',';
            }
            return results;
            """
        )
        #expect(
            shadowedAgain
                == "inherited,inherited,own,own,inherited,inherited,again,again,changed,changed,"
        )

        // `super` starts the search at one object and writes to another.
        let superAssignment = try run(
            """
            class Base {}
            Base.prototype.NAME = 'base';
            class Derived extends Base { assign(value) { super.NAME = value; } }
            const object = new Derived();
            const read = (target) => target.NAME + ',';
            let results = '';
            for (let i = 0; i < 6; i++) {
                if (i === 2) object.assign('own');
                if (i === 4) object.assign('again');
                results += object.NAME + ',' + read(object) + read(Base.prototype);
            }
            return results + [own(object), own(Derived.prototype)];
            """
        )
        #expect(
            superAssignment
                == "base,base,base,base,base,base,own,own,base,own,own,base,"
                + "again,again,base,again,again,base,true,false"
        )

        // So does `Reflect.set` with an explicit receiver.
        let reflectSet = try run(
            """
            const target = { NAME: 'target' };
            const receiver = Object.create(target);
            const frozen = Object.freeze(Object.create(target));
            const read = (object) => object.NAME + ',';
            let results = '';
            for (let i = 0; i < 6; i++) {
                if (i === 2) results += Reflect.set(target, 'NAME', 'own', receiver) + ',';
                if (i === 3) results += Reflect.set({}, 'NAME', 'rejected', frozen) + ',';
                if (i === 4) results += Reflect.set({}, 'NAME', 'again', receiver) + ',';
                results += receiver.NAME + ',' + read(receiver) + read(target) + read(frozen);
            }
            return results + [own(receiver), own(frozen)];
            """
        )
        #expect(
            reflectSet
                == "target,target,target,target,target,target,target,target,"
                + "true,own,own,target,target,false,own,own,target,target,"
                + "true,again,again,target,target,again,again,target,target,true,false"
        )

        let orderAndAttributes = try run(
            """
            class Fields { first = 1; NAME = 2; constructor() { this.last = 3; } }
            const object = {};
            object.b = 1; object[7] = 1; object.NAME = 1; object[2] = 1; object.a = 1;
            delete object.b;
            object.b = 2;
            const { writable, enumerable, configurable } = Object.getOwnPropertyDescriptor(object, 'NAME');
            return [Object.keys(object), Object.keys(new Fields()), writable, enumerable, configurable].join();
            """
        )
        #expect(orderAndAttributes == "2,7,\(name),a,b,first,\(name),last,true,true,true")
    }

    @Test("lazy built-in function properties preserve descriptor, order, deletion and integrity semantics")
    func lazyBuiltinFunctionProperties() throws {
        let context = JSContext()
        let fresh = context.makeHostFunction("sample", length: 2) { _ in .undefined }
        #expect(fresh.storedProperty("length") == nil && fresh.storedProperty("name") == nil)
        context.setGlobal("sample", value: .object(fresh))
        #expect(
            try context.evaluate(
                """
                const dLen = Object.getOwnPropertyDescriptor(sample, 'length');
                const dName = Object.getOwnPropertyDescriptor(sample, 'name');
                const initialOrder = Object.getOwnPropertyNames(sample).join(',');
                const thrower = Object.getOwnPropertyDescriptor(Function.prototype, 'caller').get;
                const tLen = Object.getOwnPropertyDescriptor(thrower, 'length');
                const tName = Object.getOwnPropertyDescriptor(thrower, 'name');
                const defined = Object.defineProperty(sample, 'length', { value: 5 });
                const orderAfterRedefine = Object.getOwnPropertyNames(defined).join(',');
                const deletedName = delete sample.name;
                const afterDelete = Object.getOwnPropertyNames(sample).join(',');
                Object.defineProperty(sample, 'name', { value: 'renamed', configurable: true });
                const orderAfterReadd = Object.getOwnPropertyNames(sample).join(',');
                const frozenFn = Object.freeze(Array.prototype.at);
                const fLen = Object.getOwnPropertyDescriptor(frozenFn, 'length');
                const fName = Object.getOwnPropertyDescriptor(frozenFn, 'name');
                [
                    dLen.value, dLen.writable, dLen.enumerable, dLen.configurable,
                    dName.value, dName.writable, dName.enumerable, dName.configurable,
                    initialOrder,
                    tLen.configurable, tName.configurable, Object.isExtensible(thrower),
                    sample.length, orderAfterRedefine,
                    deletedName, afterDelete, orderAfterReadd, sample.name,
                    Object.isFrozen(frozenFn), fLen.configurable, fName.configurable
                ].join('|');
                """
            ).description
                == "2|false|false|true|sample|false|false|true|length,name|false|false|false|5|length,name|true|length|length,name|renamed|true|false|false"
        )
    }

    @Test("lazy host interface accessors cache per realm and obey reflection and integrity rules")
    func lazyHostAccessors() throws {
        let schema = JSLazyPropertySchema(["alpha", "beta", "gamma"])

        func install(in context: JSContext, tag: String) -> JSObject {
            let proto = context.installHostInterface("Box") { interface in
                interface.lazyAccessors(
                    schema: schema,
                    get: { index, _ in .string("\(tag):\(index)") },
                    set: { _, _, _ in }
                )
            }
            let instance = context.makeHostObject(prototype: proto)
            context.setGlobal("box", value: .object(instance))
            return proto
        }

        let firstContext = JSContext()
        let firstProto = install(in: firstContext, tag: "a")
        let secondContext = JSContext()
        let secondProto = install(in: secondContext, tag: "b")

        // Untouched lazy accessors do not populate prototype storage.
        #expect(firstProto.storedProperty("alpha") == nil)
        #expect(firstProto.storedProperty("beta") == nil)
        let probe = firstContext.makeHostObject(prototype: firstProto)
        #expect(probe.inheritsStoredProperty("alpha"))
        #expect(firstProto.storedProperty("alpha") == nil)

        #expect(
            try firstContext.evaluate(
                """
                const namesBefore = Object.getOwnPropertyNames(Box.prototype).join(',');
                const hasAlpha = 'alpha' in box;
                const d1 = Object.getOwnPropertyDescriptor(Box.prototype, 'alpha');
                const d2 = Object.getOwnPropertyDescriptor(Box.prototype, 'alpha');
                const sameGetter = d1.get === d2.get && d1.set === d2.set;
                const val = box.alpha;
                const deleted = delete Box.prototype.beta;
                const hasBetaAfterDelete = 'beta' in box;
                const namesAfterDelete = Object.getOwnPropertyNames(Box.prototype).join(',');
                Object.preventExtensions(Box.prototype);
                const gammaDesc = Object.getOwnPropertyDescriptor(Box.prototype, 'gamma');
                Object.defineProperty(Box.prototype, 'gamma', { enumerable: false });
                const gammaAfterRedefine = Object.getOwnPropertyDescriptor(Box.prototype, 'gamma');
                let readdBlocked = false;
                try { Object.defineProperty(Box.prototype, 'beta', { value: 1 }); } catch { readdBlocked = true; }
                Object.freeze(Box.prototype);
                [
                    namesBefore, hasAlpha, sameGetter, d1.get.name, d1.set.name, val,
                    deleted, hasBetaAfterDelete, namesAfterDelete,
                    typeof gammaDesc.get, gammaAfterRedefine.enumerable, readdBlocked,
                    Object.isFrozen(Box.prototype),
                    Object.getOwnPropertyDescriptor(Box.prototype, 'alpha').configurable,
                    Object.getOwnPropertyDescriptor(Box.prototype, 'gamma').configurable
                ].join('|');
                """
            ).description
                == "constructor,alpha,beta,gamma|true|true|get alpha|set alpha|a:0|true|false|constructor,alpha,gamma|function|false|true|true|false|false"
        )
        #expect(!probe.inheritsStoredProperty("beta"))

        // Second realm materializes distinct getter objects and stays unaffected by first realm edits.
        #expect(try secondContext.evaluate("box.beta").description == "b:1")
        let firstAlpha = firstProto.ownProperty("alpha")
        let secondAlpha = secondProto.ownProperty("alpha")
        if case .accessor(let g1, _) = firstAlpha?.slot, case .accessor(let g2, _) = secondAlpha?.slot {
            #expect(g1 !== nil && g2 !== nil && g1 !== g2)
        } else {
            Issue.record("Expected materialized accessor descriptors in both realms")
        }
        _ = firstContext.collectCycles()
        _ = secondContext.collectCycles()
    }

    @Test("the target of a WeakRef lives until the microtasks of its turn have run")
    func weakRefTargetsOutliveMicrotasks() throws {
        let context = JSContext()
        try context.evaluate(
            """
            var log = [], refs = [new WeakRef({ x: 1 }), new WeakRef([]), new WeakRef(() => 1)];
            const look = () => { log.push(refs.every(ref => ref.deref() !== undefined)); };
            Promise.resolve().then(look).then(() => {}).then(look);
            """
        )
        try context.performMicrotaskCheckpoint()
        #expect(try context.evaluate("log.join()").description == "true,true")
        context.collectCycles()
        #expect(try context.evaluate("refs.some(ref => ref.deref())").description == "false")
    }

    @Test(
        "WeakRef validates targets, supports subclassing, keeps targets for the turn, and clears on collection"
    )
    func weakRefValidationSubclassingAndCollection() throws {
        let context = JSContext()
        #expect(
            try context.evaluate(
                """
                const throwsTypeError = fn => {
                    try { fn(); return false; } catch (error) { return error instanceof TypeError; }
                };
                const protoDesc = Object.getOwnPropertyDescriptor(WeakRef, 'prototype');
                const tagDesc = Object.getOwnPropertyDescriptor(WeakRef.prototype, Symbol.toStringTag);
                const derefDesc = Object.getOwnPropertyDescriptor(WeakRef.prototype, 'deref');

                let getterCalled = false;
                const badTarget = Object.defineProperty(Object.bind(), 'prototype', {
                    get() { getterCalled = true; return WeakRef.prototype; }
                });
                const orderChecked = throwsTypeError(() => Reflect.construct(WeakRef, [42], badTarget))
                    && !getterCalled;

                class SubWeakRef extends WeakRef {}
                const live = { label: 'live' };
                const sub = new SubWeakRef(live);
                const wellKnown = new WeakRef(Symbol.iterator);

                // AddToKeptObjects keeps an otherwise-ephemeral target alive for the current turn.
                var ephemeralRef = new WeakRef({ label: 'ephemeral' });
                const aliveInSameTurn = ephemeralRef.deref()?.label === 'ephemeral';

                [
                    WeakRef.length, WeakRef.name,
                    protoDesc.writable, protoDesc.enumerable, protoDesc.configurable,
                    tagDesc.value, tagDesc.writable, tagDesc.enumerable, tagDesc.configurable,
                    derefDesc.value.length, derefDesc.value.name,
                    Object.prototype.toString.call(sub),
                    throwsTypeError(() => WeakRef({})),
                    throwsTypeError(() => new WeakRef()),
                    throwsTypeError(() => new WeakRef(null)),
                    throwsTypeError(() => new WeakRef(1)),
                    throwsTypeError(() => new WeakRef('text')),
                    throwsTypeError(() => new WeakRef(true)),
                    throwsTypeError(() => new WeakRef(1n)),
                    throwsTypeError(() => new WeakRef(Symbol.for('shared'))),
                    throwsTypeError(() => new WeakRef.prototype.deref()),
                    throwsTypeError(() => WeakRef.prototype.deref.call({})),
                    throwsTypeError(() => WeakRef.prototype.deref.call(WeakRef.prototype)),
                    orderChecked,
                    sub instanceof SubWeakRef, sub instanceof WeakRef,
                    Object.getPrototypeOf(sub) === SubWeakRef.prototype,
                    sub.deref() === live,
                    wellKnown.deref() === Symbol.iterator,
                    aliveInSameTurn,
                ].join('|');
                """
            ).description
                == "1|WeakRef|false|false|false|WeakRef|false|false|true|0|deref|[object WeakRef]|true|true|true|true|true|true|true|true|true|true|true|true|true|true|true|true|true|true"
        )

        // After the synchronous turn ends and ClearKeptObjects runs, collection clears the target.
        context.collectCycles()
        #expect(try context.evaluate("ephemeralRef.deref() === undefined").description == "true")

        // Symbol target: live while referenced, cleared after dropped.
        try context.evaluate("var sym = Symbol('local'); var symRef = new WeakRef(sym);")
        #expect(try context.evaluate("symRef.deref() === sym").description == "true")
        try context.evaluate("sym = null;")
        #expect(try context.evaluate("symRef.deref() === undefined").description == "true")

        // Cyclic target: stays live across turns until cycle collection reclaims it.
        try context.evaluate(
            """
            var cyclicRef = (() => {
                const node = { label: 'cycle' };
                node.self = node;
                return new WeakRef(node);
            })();
            """
        )
        #expect(try context.evaluate("cyclicRef.deref()?.label").description == "cycle")
        #expect(context.collectCycles().reclaimed > 0)
        #expect(try context.evaluate("cyclicRef.deref() === undefined").description == "true")

        // Value inspection identifies WeakRef even without a prototype constructor property.
        let inspected = try context.evaluate(
            "const r = new WeakRef({}); Object.setPrototypeOf(r, null); r"
        )
        if case .object("WeakRef") = inspected.inspection {
        } else {
            Issue.record("expected WeakRef inspection, got \(inspected.inspection)")
        }
    }

    @Test("FinalizationRegistry validates arguments, supports subclassing, and handles unregister tokens")
    func finalizationRegistryValidationAndUnregister() throws {
        let context = JSContext()
        #expect(
            try context.evaluate(
                """
                const throwsTypeError = fn => {
                    try { fn(); return false; } catch (error) { return error instanceof TypeError; }
                };
                const protoDesc = Object.getOwnPropertyDescriptor(FinalizationRegistry, 'prototype');
                const tagDesc = Object.getOwnPropertyDescriptor(
                    FinalizationRegistry.prototype,
                    Symbol.toStringTag
                );
                const regDesc = Object.getOwnPropertyDescriptor(FinalizationRegistry.prototype, 'register');
                const unregDesc = Object.getOwnPropertyDescriptor(FinalizationRegistry.prototype, 'unregister');

                let getterCalled = false;
                const badTarget = Object.defineProperty(Object.bind(), 'prototype', {
                    get() { getterCalled = true; return FinalizationRegistry.prototype; }
                });
                const orderChecked = throwsTypeError(
                    () => Reflect.construct(FinalizationRegistry, [123], badTarget)
                ) && !getterCalled;

                class SubRegistry extends FinalizationRegistry {}
                const registry = new SubRegistry(() => {});
                const obj = {};
                const sym = Symbol('target');
                const tokenObj = {};
                const tokenSym = Symbol('token');

                // Multiple registrations sharing a token are all removed together.
                registry.register(obj, 'one', tokenObj);
                registry.register({}, 'two', tokenObj);
                registry.register(sym, 'three', tokenSym);
                registry.register(obj, 'explicit-undef', undefined);
                registry.register(Symbol.iterator, 'well-known', Symbol.iterator);

                const unregUnknown = registry.unregister({});
                const unregObjFirst = registry.unregister(tokenObj);
                const unregObjSecond = registry.unregister(tokenObj);
                const unregSymFirst = registry.unregister(tokenSym);
                const unregSymSecond = registry.unregister(tokenSym);
                const unregWellKnown = registry.unregister(Symbol.iterator);

                [
                    FinalizationRegistry.length, FinalizationRegistry.name,
                    protoDesc.writable, protoDesc.enumerable, protoDesc.configurable,
                    tagDesc.value, tagDesc.writable, tagDesc.enumerable, tagDesc.configurable,
                    regDesc.value.length, regDesc.value.name,
                    unregDesc.value.length, unregDesc.value.name,
                    Object.prototype.toString.call(registry),
                    throwsTypeError(() => FinalizationRegistry(() => {})),
                    throwsTypeError(() => new FinalizationRegistry()),
                    throwsTypeError(() => new FinalizationRegistry({})),
                    throwsTypeError(() => new FinalizationRegistry.prototype.register()),
                    throwsTypeError(() => new FinalizationRegistry.prototype.unregister()),
                    throwsTypeError(() => FinalizationRegistry.prototype.register.call({}, obj, 1)),
                    throwsTypeError(() => FinalizationRegistry.prototype.register.call(
                        FinalizationRegistry.prototype, obj, 1
                    )),
                    throwsTypeError(() => FinalizationRegistry.prototype.unregister.call({}, tokenObj)),
                    throwsTypeError(() => FinalizationRegistry.prototype.unregister.call(
                        FinalizationRegistry.prototype, tokenObj
                    )),
                    throwsTypeError(() => registry.register(1, 'v')),
                    throwsTypeError(() => registry.register(Symbol.for('global'), 'v')),
                    throwsTypeError(() => registry.register(obj, obj)),
                    throwsTypeError(() => registry.register(sym, sym)),
                    throwsTypeError(() => registry.register(obj, 'v', null)),
                    throwsTypeError(() => registry.register(obj, 'v', 42)),
                    throwsTypeError(() => registry.register(obj, 'v', Symbol.for('global'))),
                    throwsTypeError(() => registry.unregister(undefined)),
                    throwsTypeError(() => registry.unregister(null)),
                    throwsTypeError(() => registry.unregister(Symbol.for('global'))),
                    orderChecked,
                    registry instanceof SubRegistry, registry instanceof FinalizationRegistry,
                    Object.getPrototypeOf(registry) === SubRegistry.prototype,
                    unregUnknown, unregObjFirst, unregObjSecond, unregSymFirst, unregSymSecond, unregWellKnown,
                ].join('|');
                """
            ).description
                == "1|FinalizationRegistry|false|false|false|FinalizationRegistry|false|false|true|2|register|1|unregister|[object FinalizationRegistry]|true|true|true|true|true|true|true|true|true|true|true|true|true|true|true|true|true|true|true|true|true|true|true|false|true|false|true|false|true"
        )

        let inspected = try context.evaluate(
            "const r = new FinalizationRegistry(() => {}); Object.setPrototypeOf(r, null); r"
        )
        if case .object("FinalizationRegistry") = inspected.inspection {
        } else {
            Issue.record("expected FinalizationRegistry inspection, got \(inspected.inspection)")
        }
    }

    @Test("FinalizationRegistry delivers callbacks after collection and handles reentrancy and errors")
    func finalizationRegistryCallbackDeliveryReentrancyAndErrors() throws {
        let context = JSContext()
        try context.evaluate(
            """
            'use strict';
            var log = [];
            var liveTarget = {};
            var cancelToken = {};
            var lateCancelToken = {};
            var registry = new FinalizationRegistry(function (held) {
                log.push(`${this === undefined}:${arguments.length}:${held}`);
                if (held === 'cancel-next') {
                    registry.unregister(cancelToken);
                    registry.register(liveTarget, 'still-live');
                    Promise.resolve('microtask').then(v => log.push(v));
                }
            });

            // Registration must never invoke cleanup synchronously.
            registry.register({}, 'acyclic');
            registry.register(Symbol('ephemeral'), 'symbol');
            registry.register({}, 'cancel-next');
            registry.register({}, 'suppressed-by-callback', cancelToken);
            registry.register({}, 'omitted-held');
            registry.register({});
            (() => {
                const cycle = {};
                cycle.self = cycle;
                registry.register(cycle, 'cyclic', cycle);
            })();
            (() => {
                const cycle2 = {};
                cycle2.self = cycle2;
                registry.register(cycle2, 'cancelled-before-drain', lateCancelToken);
            })();
            // An unreachable registry must not run callbacks.
            (() => {
                const dead = new FinalizationRegistry(() => log.push('dead-registry'));
                dead.self = dead;
                dead.register({}, 'never');
            })();
            """
        )

        #expect(try context.evaluate("log.length").description == "0")
        #expect(context.collectCycles().reclaimed > 0)
        // Unregistering a collected target before checkpoint suppresses its callback.
        #expect(try context.evaluate("registry.unregister(lateCancelToken)").description == "true")

        let checkpoint = try context.performMicrotaskCheckpoint()
        #expect(checkpoint.uncaughtErrors.isEmpty)
        #expect(checkpoint.pendingJobs == 0)
        #expect(
            try context.evaluate("log.join('|')").description
                == "true:1:acyclic|true:1:symbol|true:1:cancel-next|microtask|true:1:omitted-held|true:1:undefined|true:1:cyclic"
        )

        // Held values stay alive across cycle collection until delivered and are freed afterward.
        weak var heldObject: JSObject?
        do {
            guard
                case .object(let held) = try context.evaluate(
                    """
                    var deliveredHeld = null;
                    var heldLog = [];
                    var heldRegistry = new FinalizationRegistry(value => {
                        heldLog.push(value.label);
                    });
                    (() => {
                        const target = {};
                        target.self = target;
                        const held = { label: 'kept-until-cleanup' };
                        held.self = held;
                        heldRegistry.register(target, held);
                        return held;
                    })();
                    """
                )
            else {
                Issue.record("expected held object")
                return
            }
            heldObject = held
        }
        #expect(heldObject != nil)
        // First cycle pass frees target, but held stays alive inside the pending cell.
        context.collectCycles()
        #expect(heldObject != nil)
        _ = try context.performMicrotaskCheckpoint()
        #expect(try context.evaluate("heldLog.join()").description == "kept-until-cleanup")
        // After delivery, the cyclic held value is reclaimable.
        context.collectCycles()
        #expect(heldObject == nil)

        // Throwing callbacks are reported without dropping subsequent registrations.
        try context.evaluate(
            """
            var afterThrow = [];
            var throwingRegistry = new FinalizationRegistry(value => {
                if (value === 'boom') throw new TypeError('cleanup failed');
                afterThrow.push(value);
            });
            throwingRegistry.register({}, 'boom');
            throwingRegistry.register({}, 'recovered');
            """
        )
        let errorCheckpoint = try context.performMicrotaskCheckpoint()
        #expect(errorCheckpoint.uncaughtErrors == [.type("cleanup failed")])
        #expect(errorCheckpoint.pendingJobs == 0)
        #expect(try context.evaluate("afterThrow.join()").description == "recovered")

        // Removing the last registration must leave the registry reusable. Even when a
        // checkpoint ends with a queued job, its pending count includes the new cleanup.
        let turns = JSContext(limits: JSExecutionLimits(maximumJobsPerCheckpoint: 2))
        var nested: JSJobCheckpoint?
        turns.setHostFunction("inspectQueue") { _ in
            nested = try turns.performMicrotaskCheckpoint()
            return .undefined
        }
        try turns.evaluate(
            """
            var events = [];
            var observer = new FinalizationRegistry(value => events.push(value));
            var token = {};
            observer.register({}, 'cancelled', token);
            observer.unregister(token);
            """
        )
        #expect(try turns.performMicrotaskCheckpoint().jobsRun == 0)
        try turns.evaluate(
            """
            var first = { child: {} }, second = { child: {} };
            observer.register(first, 'first');
            observer.register(second, 'second');
            Promise.resolve()
                .then(() => { first = null; })
                .then(() => { inspectQueue(); second = null; })
                .then(() => events.push('job'));
            """
        )
        #expect(try turns.performMicrotaskCheckpoint().pendingJobs == 3)
        #expect(nested?.pendingJobs == 1)
        #expect(try turns.performMicrotaskCheckpoint().pendingJobs == 1)
        #expect(try turns.performMicrotaskCheckpoint().pendingJobs == 0)
        #expect(try turns.evaluate("events.join()").description == "job,first,second")

        // Self-re-registering cleanup callbacks remain bounded by maximumJobsPerCheckpoint.
        let bounded = JSContext(limits: JSExecutionLimits(maximumJobsPerCheckpoint: 3))
        try bounded.evaluate(
            """
            var count = 0;
            var loop = new FinalizationRegistry(() => {
                count++;
                loop.register({}, 'again');
            });
            loop.register({}, 'start');
            """
        )
        let boundedCheckpoint = try bounded.performMicrotaskCheckpoint()
        #expect(boundedCheckpoint.jobsRun == 3)
        #expect(boundedCheckpoint.reachedJobLimit)
        #expect(boundedCheckpoint.pendingJobs == 1)
        #expect(try bounded.evaluate("count").description == "3")
    }

    @Test("JSString packed ASCII invariant preserves equality, hashing, indexing, and 16-byte layout")
    func jsStringPackedASCII() {
        #expect(MemoryLayout<JSString>.stride == 16)
        #expect(MemoryLayout<JSValue>.stride == 16)
        #expect(MemoryLayout<JSBigInt>.stride == 16)
        #expect(MemoryLayout<JSScope.Binding>.stride == 16)

        let empty = JSString("")
        #expect(empty.packedASCII == nil)
        #expect(empty.packedWords == nil)
        #expect(empty.isEmpty)
        #expect(empty.length == 0)

        let samples = [
            "a",
            "xy",
            "01234567",
            "012345678",
            "0123456789abc",
            "0123456789abcd",
            "0123456789abcde",
            "0123456789abcdef",
            "a\u{0}b\u{0}c",
        ]
        for sample in samples {
            let js = JSString(sample)
            let fromUTF16 = JSString(utf16: sample.utf16)
            #expect(js == fromUTF16)
            #expect(js.hashValue == fromUTF16.hashValue)
            #expect(js.keyHash == fromUTF16.keyHash)
            #expect(js.text == sample)
            #expect(js.asciiText == sample)
            #expect(js.length == sample.utf8.count)
            #expect(!js.isEmpty)
            #expect((js.packedWords != nil) == (sample.utf8.count <= JSString.maxInlineASCII))
            let packed = js.packedASCII
            #expect(packed != nil)
            if let packed {
                #expect(JSString.unpackPackedASCII(packed) == js)
                #expect(String.unpackPackedASCII(packed) == sample)
            }
            for (index, unit) in sample.utf16.enumerated() {
                #expect(js.codeUnit(at: index) == unit)
            }
            #expect(js.codeUnit(at: sample.utf16.count) == nil)
        }

        // Inline UTF-16 boundary: up to 6 code units inline (.short), 7+ on heap (.wide).
        for count in 1...9 {
            let sample = String(repeating: "\u{00E9}", count: count)
            let js = JSString(sample)
            let fromUTF16 = JSString(utf16: sample.utf16)
            #expect(js == fromUTF16)
            #expect(js.hashValue == fromUTF16.hashValue)
            #expect(js.keyHash == fromUTF16.keyHash)
            #expect(js.text == sample)
            #expect(js.length == count)
            #expect((js.inlineWords != nil) == (count <= JSString.maxInlineUTF16))
            for index in 0..<count {
                #expect(js.codeUnit(at: index) == 0x00E9)
            }
        }

        // Concatenation stays inline up to 13 ASCII bytes and spills cleanly to narrow at 14 bytes,
        // while packedASCII continues to cover 14..16 byte ASCII keys for FastStringMap/JSShape.
        let combined13 = JSString("abcdefg") + JSString("012345")
        #expect(combined13.packedWords != nil)
        #expect(combined13 == JSString("abcdefg012345"))
        let combined14 = combined13 + JSString("6")
        #expect(combined14.packedWords == nil)
        #expect(combined14.packedASCII != nil)
        #expect(combined14 == JSString("abcdefg0123456"))
        #expect(combined14.keyHash == JSString("abcdefg0123456").keyHash)

        let left8 = JSString("abcdefgh")
        let right8 = JSString("01234567")
        let combined16 = left8 + right8
        #expect(combined16.packedASCII != nil)
        #expect(combined16 == JSString("abcdefgh01234567"))
        #expect(combined16.text == "abcdefgh01234567")

        let combined17 = combined16 + JSString("Z")
        #expect(combined17.packedASCII == nil)
        #expect(combined17 == JSString("abcdefgh01234567Z"))
        #expect(combined17.hashValue == JSString("abcdefgh01234567Z").hashValue)

        let boundary = JSString("a") + JSString("123456789012345")
        #expect(boundary.packedASCII != nil)
        #expect(boundary.text == "a123456789012345")

        let nonASCII = JSString("é")
        #expect(nonASCII.packedASCII == nil)
        #expect(nonASCII.text == "é")
        #expect((JSString("x") + nonASCII).text == "xé")
        #expect((empty + JSString("hello")) == JSString("hello"))
        #expect((JSString("hello") + empty) == JSString("hello"))
        #expect(JSString("a\u{0}b") != JSString("a"))
        #expect(JSString("a\u{0}") != JSString("a"))
    }

    @Test("copies of a string-keyed map change independently")
    func fastStringMapCopies() {
        let long = JSString("a name of more than sixteen bytes")
        var map: FastStringMap<JSString, Int> = ["alpha": 1, "beta": 2, long: 3]
        let copy = map
        map["alpha"] = 10
        map["beta"] = nil
        map[long] = 30
        map["gamma"] = 4
        #expect([map["alpha"], map["beta"], map[long], map["gamma"]] == [10, nil, 30, 4])
        #expect([copy["alpha"], copy["beta"], copy[long], copy["gamma"]] == [1, 2, 3, nil])
    }

    @Test("scopes that start with the same names change independently", arguments: [2, 40])
    func scopesShareNames(count: Int) {
        let names = (0..<count).map { "n\($0)" } + ["aNameOfMoreThanSixteenBytes"]
        let first = JSScope(parent: nil)
        for (index, name) in names.enumerated() { first.declare(name, .number(Double(index))) }
        let second = JSScope(parent: nil)
        second.copyBindings(of: first)
        func numbers(_ scope: JSScope) -> [Double?] {
            (names + ["added"]).map { name in
                guard case .number(let number)? = scope.binding(named: name)?.value else { return nil }
                return number
            }
        }
        let initial = names.indices.map { Double($0) as Double? } + [nil]
        #expect(numbers(second) == initial)

        // Names that come and go take the place of each other.
        for _ in 0..<200 {
            second.setBinding(named: "n1", nil)
            second.declare("added", .number(-1))
            #expect(second.binding(named: "n1") == nil)
            second.setBinding(named: "added", nil)
            second.declare("n1", .number(-2))
        }
        second.setBinding(named: names[count], nil)
        second.declare("added", .number(-3))
        first.declare("n0", .number(-4))
        #expect(numbers(second) == [0, -2] + initial[2..<count] + [nil, -3])
        #expect(numbers(first) == [-4] + initial[1...])
        #expect(Set(second.bindings.keys.map(\.text)) == Set(names.dropLast() + ["added"]))
    }

    @Test("a cache can identify where an object has a property unless something else can supply it")
    func objectShapeIdentity() throws {
        let context = JSContext()
        func object(_ source: String) throws -> JSObject {
            guard case .object(let object) = try context.evaluate(source) else {
                throw JSError.type("expected an object")
            }
            return object
        }
        let first = try object("({ x: 1, y: 2 })")
        let second = try object("({ x: 3, y: 4 })")
        #expect(first.shapeID != 0 && first.shapeID == second.shapeID)
        #expect(first.observedShapeID(absence: true) == first.shapeID)

        // Only a change of the keys or the attributes gives an object another identity.
        let shared = first.shapeID
        #expect(first.fastSetOwnData(JSIdentifier("x"), .number(5)))
        #expect(first.shapeID == shared)
        first.defineOwn("z", JSProperty(slot: .data(.null)))
        #expect(first.shapeID != shared && first.shapeID != 0)
        first.removeOwn("z")
        #expect(first.shapeID == shared)
        first.defineOwn("x", JSProperty(slot: .data(.number(5)), writable: false))
        #expect(first.shapeID != shared && !first.fastSetOwnData(JSIdentifier("x"), .number(6)))
        #expect(first.storedData(packed: "x".packedASCII!)?.description == "5")

        // An object with its own shape follows the identity which that shape gains and loses.
        second.useDictionaryProperties()
        #expect(second.shapeID == 0)
        let own = try #require(second.observedShapeID(absence: true))
        #expect(second.shapeID == own)
        second.defineOwn("z", JSProperty(slot: .data(.null)))
        #expect(second.shapeID == 0)

        // A trap or the host can supply any property.
        #expect(try object("new Proxy({}, {})").shapeID == 0)
        let live = try object("({ x: 1 })")
        live.defineLiveProperties(keys: { ["other"] }, value: { $0 == "other" ? .number(7) : nil })
        #expect(live.shapeID == 0 && live.observedShapeID(absence: false) == nil)
        #expect(live.fastContainsOwn("x") == true && live.fastContainsOwn("other") == nil)
        #expect(!live.fastSetOwnData(JSIdentifier("x"), .number(9)))
        #expect(live["x"]?.description == "1" && live["other"]?.description == "7")

        // An object without a realm shares no shapes.
        let detached = JSObject()
        detached.defineOwn("x", JSProperty(slot: .data(.number(1))))
        #expect(detached.shapeID == 0 && detached["x"]?.description == "1")
    }

    @Test("stored properties keep their order and attributes when a value or an attribute changes")
    func storedPropertyAccess() throws {
        let symbol = JSSymbol("tag")
        let long = "a name of more than sixteen characters"
        for key in [.string("short"), .string(long), .symbol(symbol)] as [JSPropertyKey] {
            let object = JSObject()
            object.useDictionaryProperties()
            object.setStored(key, JSProperty(slot: .data(.number(1))))
            #expect(object.storedProperty(key)?.isPlainData == true)
            let reserved = object.shape.reserveSequences(1)
            object.setStored("late", .hidden(.null))
            object.setStored("reserved", .hidden(.null), sequence: reserved)

            // A new value keeps the attributes, and new attributes keep the position.
            object.setStored(key, JSProperty(slot: .data(.number(2)), enumerable: false))
            object.setStored(key, JSProperty(slot: .data(.number(3)), enumerable: false))
            let hidden = try #require(object.storedProperty(key))
            #expect(!hidden.enumerable && hidden.configurable && hidden.sequence == 0)
            #expect(object.storedProperty("reserved")?.sequence == 1)
            #expect(object.storedProperty("late")?.sequence == 2)

            object.restrictStored(.freeze)
            #expect(!object.extensible)
            let frozen = try #require(object.storedProperty(key))
            #expect(!frozen.writable && !frozen.configurable && !frozen.enumerable)
            guard case .data(.number(3)) = frozen.slot else {
                Issue.record("a rejected write changed the value")
                return
            }

            object.setStored(key, JSProperty(slot: .accessor(getter: nil, setter: nil)))
            #expect(object.storedProperty(key)?.isAccessor == true)
            var keys: [JSPropertyKey] = []
            object.forEachStored { key, _ in keys.append(key) }
            #expect(keys == [key, "reserved", "late"])

            object.removeStored(key)
            #expect(object.storedProperty(key) == nil)
            #expect(object.hasStoredNames && !object.hasStoredSymbols && !object.mayHoldIndexKeys)
            object.setStored("12", JSProperty(slot: .data(.null)))
            #expect(object.mayHoldIndexKeys)
        }
    }

    @Test("own keys keep their creation order across names, symbols, lazy names and deletions")
    func ownKeyOrder() throws {
        let context = JSContext()
        let host = context.makeHostObject(prototype: context.interpreter.objectPrototype)
        host.defineOwn("early", JSProperty(slot: .data(.number(1))))
        host.defineLazyProperties(schema: JSLazyPropertySchema(["one", "two", "three"])) {
            JSProperty(slot: .data(.number(Double($0))))
        }
        context.setGlobal("host", value: .object(host))
        let result = try context.evaluate(
            """
            (() => {
                const keys = (object) => Reflect.ownKeys(object).map(String).join();
                const mark = Symbol('mark'), other = Symbol('other');
                const out = [];
                const object = { b: 1, [mark]: 1, 3: 1, a: 1, [other]: 1, 1: 1 };
                delete object.b;
                delete object[mark];
                object.b = 1;
                object[mark] = 1;
                out.push(keys(object));
                function sample() {}
                sample.extra = 1;
                delete sample.name;
                Object.defineProperty(sample, 'name', { value: 'again' });
                out.push(keys(sample));
                host.late = 1;
                host.three;
                delete host.one;
                host.one = 1;
                out.push(keys(host));
                host.two;
                out.push(keys(host));
                return out.join('|');
            })()
            """
        )
        #expect(
            result.description
                == "1,3,a,b,Symbol(other),Symbol(mark)|length,prototype,extra,name"
                + "|early,two,three,late,one|early,two,three,late,one"
        )
    }

    @Test("a property that changes between a value and an accessor keeps its place and its neighbors")
    func dataAndAccessorReplaceEachOther() throws {
        let result = try JSContext().evaluate(
            """
            (() => {
                const out = [];
                for (const removes of [false, true]) {
                    const object = { gone: 0, a: 1, b: 2, c: 3 };
                    if (removes) delete object.gone;
                    const read = () => out.push([object.a, object.b, object.c, Object.keys(object).length].join());
                    let last = 0;
                    const pair = { get() { return last; }, set(value) { last = value * 2; } };
                    for (let i = 1; i < 3; i++) {
                        Object.defineProperty(object, 'b', pair);
                        object.b = 10 * i;
                        read();
                        Object.defineProperty(object, 'b', { value: i, writable: true });
                        object.b += 5;
                        read();
                    }
                    out.push(Object.keys(object).slice(-3).join(''));
                }
                return out.join('|');
            })()
            """
        )
        #expect(
            result.description
                == "1,20,3,4|1,6,3,4|1,40,3,4|1,7,3,4|abc|1,20,3,3|1,6,3,3|1,40,3,3|1,7,3,3|abc"
        )
    }

    @Test("a host accessor can be replaced, deleted and added again beside others")
    func hostAccessorReplacement() {
        let context = JSContext()
        let object = context.makeHostObject(prototype: context.interpreter.objectPrototype)
        weak var released: JSObject?
        do {
            let captured = JSObject()
            released = captured
            object.defineAccessor("a", getter: { .object(captured) })
        }
        object.defineAccessor("b", getter: { .number(2) })
        #expect(released != nil)
        object.defineAccessor("a", getter: { .number(1) })
        #expect(released == nil)
        #expect(object["a"]?.description == "1" && object["b"]?.description == "2")
        object.removeOwn("a")
        object.defineAccessor("c", getter: { .number(3) })
        #expect(object["a"] == nil && object["b"]?.description == "2" && object["c"]?.description == "3")
        object.defineLiveProperties(keys: { ["d"] }, value: { $0 == "d" ? .number(4) : nil })
        #expect(object["b"]?.description == "2" && object["d"]?.description == "4")
    }

    @Test("releasing a host accessor can use the object it belonged to", arguments: [true, false])
    func hostAccessorReleaseUsesObject(replaces: Bool) {
        final class Observer {
            let body: () -> Void
            init(_ body: @escaping () -> Void) { self.body = body }
            deinit { body() }
        }
        let context = JSContext()
        let object = context.makeHostObject(prototype: context.interpreter.objectPrototype)
        var seen: [String?] = []
        do {
            let observer = Observer { [unowned object] in
                seen = ["a", "b"].map { object[$0]?.description }
                object["c"] = .number(3)
            }
            object.defineAccessor("a", getter: { withExtendedLifetime(observer) { .null } })
        }
        object.defineAccessor("b", getter: { .number(2) })
        #expect(seen.isEmpty)
        if replaces { object.defineAccessor("a", getter: { .number(1) }) } else { object.removeOwn("a") }
        #expect(seen == [replaces ? "1" : nil, "2"])
        #expect(object.ownKeys() == (replaces ? ["a", "b", "c"] : ["b", "c"]))
    }

    @Test("a host accessor that a script locks cannot be redefined")
    func lockedHostAccessor() throws {
        let context = JSContext()
        let host = context.makeHostObject(prototype: context.interpreter.objectPrototype)
        var current = 1.0
        for name in ["open", "locked", "frozen"] {
            host.defineAccessor(name, getter: { .number(current) }, setter: { _ in current += 1 })
        }
        context.setGlobal("host", value: .object(host))
        let result = try context.evaluate(
            """
            (() => {
                const define = (name, descriptor) => Reflect.defineProperty(host, name, descriptor);
                const out = [define('locked', { writable: false, configurable: false })];
                out.push(define('locked', { value: 9 }), define('locked', { writable: true }));
                out.push(define('locked', { value: 1 }), host.locked);
                out.push(define('open', { value: 9 }), host.open);
                Object.freeze(host);
                host.frozen = 5;
                out.push(host.frozen);
                return out.join();
            })()
            """
        )
        #expect(result.description == "true,false,false,true,1,true,9,2")
    }

    @Test("values that the host stores do not hide a trap or the length of an array")
    func hostWritesToExoticObjects() throws {
        let context = JSContext()
        guard
            case .object(let proxy) = try context.evaluate(
                "globalThis.proxy = new Proxy({ c: 'target' }, { get: (_, key) => 'trap ' + String(key) })"
            ), case .object(let array) = try context.evaluate("globalThis.array = [1, 2, 3]")
        else {
            Issue.record("expected objects")
            return
        }
        proxy["c"] = .string("host")
        array["length"] = .number(1)
        array["name"] = .string("host")
        let result = try context.evaluate(
            """
            (() => {
                const out = [];
                for (let i = 0; i < 3; i++) out.push(proxy.c, proxy['c'], array.length, array['length'], array.name);
                with (Object.create(proxy)) out.push(typeof c);
                return out.join();
            })()
            """
        )
        let round = "trap c,trap c,3,3,host"
        #expect(result.description == "\(round),\(round),\(round),string")
    }

    @Test(
        "names that a script computes do not each leave a shape",
        arguments: [
            "Object.defineProperty(object, name, { value: 1 })",
            "Object.defineProperties(object, { [name]: { value: 1, enumerable: true } })",
            "Reflect.defineProperty(object, name, { get() {} })",
            "object.__defineGetter__(name, () => 1)",
            "Reflect.set(object, name, 1)",
            "new Proxy(object, {})[name] = 1",
        ]
    )
    func computedNamesShareNoShapes(statement: String) throws {
        let context = JSContext()
        let shapes = context.interpreter.realm.shapes
        let before = shapes.count
        let result = try context.evaluate(
            """
            (() => {
                globalThis.kept = [];
                for (let i = 0; i < 100; i++) {
                    const object = {};
                    for (let j = 0; j < 40; j++) { const name = `n${i}_${j}`; \(statement); }
                    kept.push(object);
                }
                return kept.every((object, i) =>
                    Reflect.ownKeys(object).every((key, j) => key === `n${i}_${j}`) && `n${i}_39` in object);
            })()
            """
        )
        #expect(result.description == "true")
        // At most 64 objects share the start of their keys, each with at most 32 of them.
        #expect(shapes.count - before < 64 * 32 + 200)
    }

    @Test("an arguments object mirrors its parameters in both directions")
    func argumentsMirrorParameters() throws {
        let result = try JSContext().evaluate(
            """
            (() => {
                const out = [];
                function mapped(a, b) {
                    const read = (object, key) => object[key];
                    arguments.tag = 'tag';
                    for (let i = 0; i < 3; i++) {
                        a = i;
                        out.push(arguments[0], arguments['0'], read(arguments, 0), read(arguments, '0'));
                        arguments[0] = i + 10;
                        out.push(a);
                        arguments['1'] = i + 20;
                        out.push(b, arguments.tag);
                    }
                    delete arguments[0];
                    a = 99;
                    out.push(arguments[0], arguments.length);
                }
                mapped(1, 2);
                return out.join();
            })()
            """
        )
        #expect(
            result.description
                == "0,0,0,0,10,20,tag,1,1,1,1,11,21,tag,2,2,2,2,12,22,tag,,2"
        )
    }

    @Test(
        "push calls a setter that a prototype gained for the next index",
        arguments: ["Array.prototype", "Object.prototype"]
    )
    func pushHonorsInheritedSetter(prototype: String) throws {
        let result = try JSContext().evaluate(
            """
            (() => {
                const list = [];
                const calls = [];
                const append = (value) => list.push(value);
                append(1);
                append(2);
                Object.defineProperty(\(prototype), 2, {
                    configurable: true,
                    set(value) { calls.push(value); }
                });
                append(3);
                const own = Object.hasOwn(list, 2);
                delete \(prototype)[2];
                append(4);
                return [calls, own, list.length, Object.keys(list)].join('|');
            })()
            """
        )
        #expect(result.description == "3|false|4|0,1,3")
    }

    @Test("TypedArray fast paths preserve numeric edge cases and string-keyed lookups")
    func typedArrayFastPathEdgeCases() throws {
        let context = JSContext()
        let result = try context.evaluate(
            """
            const f32 = new Float32Array(4);
            f32[0] = 1.5; f32[1] = -0; f32[2] = NaN; f32[3] = Infinity;
            const f64 = new Float64Array(2);
            f64[0] = 3.25; f64['1'] = -Infinity;
            const i32 = new Int32Array(3);
            i32[0] = 2147483647; i32[1] = 2147483648; i32[2] = -2147483649;
            const u32 = new Uint32Array(2);
            u32[0] = -1; u32[1] = 4294967296 + 5;
            const u16 = new Uint16Array(2);
            u16[0] = -1; u16[1] = 65538;
            const u8 = new Uint8Array(3);
            u8[0] = 255; u8[1] = 256; u8[2] = -1;
            const clamped = new Uint8ClampedArray(6);
            clamped[0] = -5; clamped[1] = 0.5; clamped[2] = 1.5;
            clamped[3] = 255.6; clamped[4] = NaN; clamped[5] = Infinity;
            [
                f32['0'], Object.is(f32[1], -0), Number.isNaN(f32[2]), f32[3],
                f64[0], f64['1'],
                i32[0], i32[1], i32[2],
                u32[0], u32[1],
                u16[0], u16[1],
                u8[0], u8[1], u8[2],
                clamped.join(','),
                f32['-0'] === undefined,
            ].join('|')
            """
        )
        #expect(
            result.description
                == "1.5|true|true|Infinity|3.25|-Infinity|2147483647|-2147483648|2147483647|4294967295|5|65535|2|255|0|255|0,0,2,255,0,255|true"
        )
    }

    @Test("JSRegistry.snapshotRecent filters without retaining skipped entries")
    func registrySnapshotRecentFiltered() {
        let registry = JSRegistry<JSScope>()
        var buffer = ContiguousArray<Unmanaged<JSScope>>()

        // Empty registry clears any stale contents in buffer.
        let stale = JSScope(parent: nil)
        buffer.append(.passUnretained(stale))
        registry.snapshotRecent(where: { _ in true }, into: &buffer)
        #expect(buffer.isEmpty)

        var scopes: [JSScope] = []
        for index in 0..<8 {
            let scope = JSScope(parent: nil)
            scope.registeredInRealm = true
            if index.isMultiple(of: 2) {
                scope.bindings["x"] = JSScope.Binding(value: .object(JSObject()), mutable: true)
            } else {
                scope.bindings["x"] = JSScope.Binding(value: .number(Double(index)), mutable: true)
            }
            scopes.append(scope)
            registry.append(.passRetained(scope))
        }

        // All filtered out leaves buffer empty and does not retain any scope.
        // Each scope has two strong references: `scopes` and `registry`.
        let expectedRetainCount = JSRealm.singleScopeRetainCount + 1
        registry.snapshotRecent(where: { _ in false }, into: &buffer)
        #expect(buffer.isEmpty)
        for index in scopes.indices {
            #expect(JSRealm.rawScopeRetainCount(.passUnretained(scopes[index])) == expectedRetainCount)
        }

        // Partial filter retains only matching entries and inspects skipped entries at baseline retain count.
        var sawUnmatchedAtBaseline = true
        var sawMatchedWithZeroExtraRetain = true
        registry.snapshotRecent(
            where: { scope in
                let retainCount = JSRealm.rawScopeRetainCount(.passUnretained(scope))
                if !scope.canFormIsolatedClosureCycle {
                    if retainCount != expectedRetainCount { sawUnmatchedAtBaseline = false }
                    return false
                }
                if retainCount != expectedRetainCount { sawMatchedWithZeroExtraRetain = false }
                return true
            },
            into: &buffer
        )
        #expect(sawUnmatchedAtBaseline)
        #expect(sawMatchedWithZeroExtraRetain)
        #expect(buffer.count == 4)
        for ref in buffer {
            #expect(ref._withUnsafeGuaranteedRef { $0.canFormIsolatedClosureCycle })
            #expect(JSRealm.rawScopeRetainCount(ref) == expectedRetainCount + 1)
            ref.release()
        }
        buffer.removeAll(keepingCapacity: true)
        for index in scopes.indices {
            #expect(JSRealm.rawScopeRetainCount(.passUnretained(scopes[index])) == expectedRetainCount)
        }

        // After settling, recent snapshot is empty and clears prior buffer contents.
        registry.snapshotRecent(where: { $0.canFormIsolatedClosureCycle }, into: &buffer)
        #expect(buffer.count == 4)
        for ref in buffer { ref.release() }
        registry.settle()
        registry.snapshotRecent(where: { _ in true }, into: &buffer)
        #expect(buffer.isEmpty)
    }
}
