import Foundation
import Testing

@testable import JavaScript

@Suite("Structured JavaScript value cloning")
struct StructuredCloneTests {
    @Test("cloning dates and regular expressions preserves internal values and rebuilds aliases")
    func clonesIntrinsicValuesInReceivingRealm() throws {
        let sender = JSContext()
        let receiver = JSContext()
        let value = try sender.evaluate(
            """
            const date = new Date(-1234);
            const expression = new RegExp("a/b", "ig");
            expression.lastIndex = 3;
            const poison = { enumerable: true, get() { throw new Error("observable read"); } };
            Object.defineProperty(date, "getTime", poison);
            Object.defineProperty(expression, "source", poison);
            Object.defineProperty(expression, "flags", poison);
            [date, new Date(NaN), expression, date, expression]
            """
        )
        let clone = try sender.serializeStructuredClone(value)
        sender.invalidate()
        try receiver.evaluate(
            """
            const OriginalDate = Date, OriginalRegExp = RegExp;
            Date = RegExp = function() { throw new Error("observable construction"); };
            """
        )
        receiver.setGlobal("copy", value: try receiver.reconstructStructuredClone(clone))
        #expect(
            try receiver.evaluate(
                """
                const [date, invalid, expression, sameDate, sameExpression] = copy;
                date instanceof OriginalDate && date === sameDate && date.getTime() === -1234 &&
                    invalid instanceof OriginalDate && Number.isNaN(invalid.getTime()) &&
                    expression instanceof OriginalRegExp && expression === sameExpression &&
                    expression.lastIndex === 0 && expression.flags === "gi" &&
                    expression.test("A/b") && expression.lastIndex === 3
                """
            ).description == "true"
        )
    }

    @Test("cloning copies the backing bytes once and preserves distinct overlapping views")
    func clonesViewsInReceivingRealm() throws {
        let sender = JSContext()
        let receiver = JSContext()
        let source = try sender.evaluate(
            """
            const bytes = new Uint8Array([9, 8, 7, 6]);
            const tail = bytes.subarray(1, 3);
            const data = new DataView(bytes.buffer, 2, 2);
            [tail, data, bytes.buffer, tail, bytes, new Int32Array(bytes.buffer), new Uint8ClampedArray(bytes.buffer)]
            """
        )
        let clone = try sender.serializeStructuredClone(source)
        try sender.evaluate("bytes[2] = 99")
        receiver.setGlobal("copy", value: try receiver.reconstructStructuredClone(clone))
        #expect(
            try receiver.evaluate(
                """
                const [tail, data, buffer, again, bytes, words, clamped] = copy;
                const initial = data.getUint8(0);
                tail[1] = 42;
                tail instanceof Uint8Array && data instanceof DataView && buffer instanceof ArrayBuffer &&
                    words instanceof Int32Array && words.length === 1 && words.buffer === buffer &&
                    clamped instanceof Uint8ClampedArray && clamped[2] === 42 &&
                    tail === again && tail !== bytes && tail.buffer === buffer && data.buffer === buffer &&
                    bytes.buffer === buffer && tail.byteOffset === 1 && tail.length === 2 &&
                    data.byteOffset === 2 && data.byteLength === 2 && initial === 7 &&
                    data.getUint8(0) === 42 && bytes[2] === 42 && bytes[3] === 6
                """
            ).description == "true"
        )
        #expect(try sender.evaluate("bytes[2]").description == "99")
    }

    @Test("cloning keeps a buffer resizable and a view tracking its length")
    func clonesResizableBuffers() throws {
        let sender = JSContext()
        let receiver = JSContext()
        let source = try sender.evaluate(
            """
            const buffer = new ArrayBuffer(3, {maxByteLength: 6});
            const fixed = new Uint8Array(buffer, 1, 2);
            [new Uint8Array(buffer, 1).fill(5), fixed]
            """
        )
        let clone = try sender.serializeStructuredClone(source)
        let decoded = try JSONDecoder().decode(
            JSStructuredClone.self,
            from: JSONEncoder().encode(clone)
        )
        #expect(decoded == clone)
        receiver.setGlobal("copy", value: try receiver.reconstructStructuredClone(decoded))
        #expect(
            try receiver.evaluate(
                """
                const [tracking, part] = copy;
                tracking.buffer.resize(5);
                [tracking.join("-"), part.length, tracking.buffer.maxByteLength].join()
                """
            ).description == "5-5-0-0,2,6"
        )
        try sender.evaluate("buffer.resize(1)")
        #expect(throws: JSStructuredCloneError.unsupportedValue) {
            try sender.serializeStructuredClone(source)
        }
    }

    @Test("transfer detaches all source views and preserves offsets in the receiving realm")
    func transfersOverlappingViews() throws {
        let sender = JSContext()
        let receiver = JSContext()
        let source = try sender.evaluate(
            """
            const values = new Float64Array([1, -2.5]);
            const tail = values.subarray(1);
            const bytes = new Int8Array(values.buffer, 8);
            [tail, bytes]
            """
        )
        let transfer = try sender.evaluate("[values.buffer]")
        let clone = try sender.withStructuredClone(source, transfer: .sequence(transfer)) { $0 }
        #expect(try sender.evaluate("tail.length === 0 && bytes.byteLength === 0").description == "true")
        receiver.setGlobal("copy", value: try receiver.reconstructStructuredClone(clone))
        #expect(
            try receiver.evaluate(
                """
                const [tail, bytes] = copy;
                tail instanceof Float64Array && tail.byteOffset === 8 && tail[0] === -2.5 &&
                    bytes instanceof Int8Array && tail.buffer === bytes.buffer && bytes.byteOffset === 8
                """
            ).description == "true"
        )
    }

    @Test("cloning rebuilds cycles, repeated references, holes, and array properties")
    func rebuildsGraphInReceivingRealm() throws {
        let sender = JSContext()
        let receiver = JSContext()
        let value = try sender.evaluate(
            "var child = { label: 'value', empty: undefined, none: null, enabled: true, count: 4, wide: 2n ** 80n }; child.self = child; var source = [, child, child]; source.note = child; source"
        )

        let clone = try sender.serializeStructuredClone(value)
        _ = try sender.evaluate("child.label = 'changed'; source.note = {}; source")
        sender.invalidate()
        receiver.setGlobal("copy", value: try receiver.reconstructStructuredClone(clone))

        #expect(
            try receiver.evaluate(
                "copy.length === 3 && !copy.hasOwnProperty('0') && copy[1] === copy[2] && copy[1] === copy.note && copy[1].self === copy[1] && copy[1].label === 'value' && copy[1].empty === undefined && copy[1].none === null && copy[1].enabled === true && copy[1].count === 4 && copy[1].wide === 1n << 80n"
            ).description == "true"
        )
        #expect(throws: JSError.type("structured-clone value belongs to a different context")) {
            try receiver.serializeStructuredClone(value)
        }
    }

    @Test("cloning reads enumerable properties in order and ignores non-enumerable values")
    func readsEnumerablePropertiesInOrder() throws {
        let context = JSContext()
        let value = try context.evaluate(
            """
            var reads = [];
            var source = [1, 2, 3];
            source.K = 7;
            source.K = 2;
            Object.defineProperty(source, "0", {
                get() {
                    reads.push("first");
                    source.length = 2;
                    Object.defineProperty(source, "1", { enumerable: false });
                    return 1;
                }
            });
            Object.defineProperty(source, "1", {
                get() { reads.push("second"); return 2; }
            });
            Object.defineProperty(source, "hidden", { value: 3 });
            source
            """
        )

        let clone = try context.serializeStructuredClone(value)
        #expect(try context.evaluate("reads.join(',')").description == "first,second")

        let receiver = JSContext()
        receiver.setGlobal("copy", value: try receiver.reconstructStructuredClone(clone))
        #expect(try receiver.evaluate("copy.K - copy.K").description == "5")
        #expect(
            try receiver.evaluate(
                "copy.length === 3 && copy[0] === 1 && copy[1] === 2 && !(2 in copy) && !('hidden' in copy)"
            )
            .description == "true"
        )
    }

    @Test("cloning propagates property reads and rejects unsupported values")
    func rejectsUnsupportedValuesWithoutAClone() throws {
        let context = JSContext()
        let throwing = try context.evaluate("({ get value() { throw new TypeError('read failure'); } })")
        #expect(throws: JSError.type("read failure")) {
            try context.serializeStructuredClone(throwing)
        }

        for source in ["function value() {} value", "Symbol('value')", "new Proxy(new Date(), {})"] {
            #expect(throws: JSStructuredCloneError.unsupportedValue) {
                try context.serializeStructuredClone(try context.evaluate(source))
            }
        }
    }

    @Test("cloning enforces graph depth and byte limits")
    func enforcesLimits() throws {
        let context = JSContext()
        let nested = try context.evaluate("let tree = 7; for (let i = 0; i < 300; i++) tree = [tree]; tree")
        let clone = try context.reconstructStructuredClone(context.serializeStructuredClone(nested))
        context.setGlobal("cloned", value: clone)
        #expect(
            try context.evaluate("for (let i = 0; i < 300; i++) cloned = cloned[0]; cloned").description
                == "7"
        )
        #expect(throws: JSStructuredCloneError.maximumDepthExceeded) {
            try context.serializeStructuredClone(
                try context.evaluate("({ child: { child: {} } })"),
                limits: .init(maximumDepth: 1)
            )
        }
        for source in ["'text'", "new Date(0)", "/ab/gi"] {
            #expect(throws: JSStructuredCloneError.maximumByteCountExceeded) {
                try context.serializeStructuredClone(
                    try context.evaluate(source),
                    limits: .init(maximumBytes: 3)
                )
            }
        }
        let expression = try context.serializeStructuredClone(context.evaluate("/abc/"))
        let limited = JSContext(limits: .init(maximumSourceLength: 2))
        #expect(
            throws: JSError.budgetExceeded("regular expression source is larger than maximumSourceLength")
        ) {
            try limited.reconstructStructuredClone(expression)
        }
        let value = try context.evaluate("new Uint8Array(8)")
        let buffer = try context.evaluate("new ArrayBuffer(1)")
        let transfers = try context.makeArray([buffer])
        #expect(throws: JSStructuredCloneError.maximumByteCountExceeded) {
            try context.withStructuredClone(
                value,
                transfer: .sequence(transfers),
                limits: .init(maximumBytes: 4)
            ) { $0 }
        }
        #expect(throws: JSStructuredCloneError.maximumNodeCountExceeded) {
            try context.serializeStructuredClone(value, limits: .init(maximumNodes: 1))
        }
        #expect(throws: JSError.budgetExceeded("queue full")) {
            try context.withStructuredClone(value, transfer: .sequence(transfers)) { _ in
                throw JSError.budgetExceeded("queue full")
            }
        }
        #expect(try context.copiedArrayBufferBytes(buffer) == [0])
    }

    @Test("clone input rejects invalid intrinsic values and view references")
    func rejectsMalformedIntrinsicValues() throws {
        let context = JSContext()
        for node in [
            JSStructuredCloneNode.view(.typedArray(.uint8), buffer: 1, byteOffset: 0, byteLength: 0),
            .view(.typedArray(.uint32), buffer: 0, byteOffset: 0, byteLength: 1),
            .view(.dataView, buffer: 0, byteOffset: 1, byteLength: Int.max),
            .view(.typedArray(.uint8), buffer: 0, byteOffset: 0, byteLength: nil),
            .resizableArrayBuffer([1, 2], maximumLength: 1),
            .date(.infinity),
            .regExp(source: "(", flags: ""),
            .regExp(source: "", flags: "gg"),
        ] {
            let clone = JSStructuredClone(root: .reference(1), nodes: [.arrayBuffer([1]), node])
            #expect(throws: JSStructuredCloneError.invalidGraph) {
                try context.reconstructStructuredClone(clone)
            }
        }
    }
}
