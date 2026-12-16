import Testing

@testable import JavaScript

@Suite("Structured JavaScript value cloning")
struct StructuredCloneTests {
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

    @Test("cloning rebuilds cycles, repeated references, holes, and array properties")
    func rebuildsGraphInReceivingRealm() throws {
        let sender = JSContext()
        let receiver = JSContext()
        let value = try sender.evaluate(
            "var child = { label: 'value', empty: undefined, none: null, enabled: true, count: 4 }; child.self = child; var source = [, child, child]; source.note = child; source"
        )

        let clone = try sender.serializeStructuredClone(value)
        _ = try sender.evaluate("child.label = 'changed'; source.note = {}; source")
        sender.invalidate()
        receiver.setGlobal("copy", value: try receiver.reconstructStructuredClone(clone))

        #expect(
            try receiver.evaluate(
                "copy.length === 3 && !copy.hasOwnProperty('0') && copy[1] === copy[2] && copy[1] === copy.note && copy[1].self === copy[1] && copy[1].label === 'value' && copy[1].empty === undefined && copy[1].none === null && copy[1].enabled === true && copy[1].count === 4"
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

        for source in ["function value() {} value", "Symbol('value')", "new Date()"] {
            #expect(throws: JSStructuredCloneError.unsupportedValue) {
                try context.serializeStructuredClone(try context.evaluate(source))
            }
        }
    }

    @Test("cloning enforces graph depth and byte limits")
    func enforcesLimits() throws {
        let context = JSContext()
        #expect(throws: JSStructuredCloneError.maximumDepthExceeded) {
            try context.serializeStructuredClone(
                try context.evaluate("({ child: { child: {} } })"),
                limits: .init(maximumDepth: 1)
            )
        }
        #expect(throws: JSStructuredCloneError.maximumByteCountExceeded) {
            try context.serializeStructuredClone(
                try context.evaluate("'text'"),
                limits: .init(maximumBytes: 3)
            )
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

    @Test("clone input rejects invalid backing references and ranges before allocating views")
    func rejectsMalformedViewReferences() throws {
        let context = JSContext()
        for node in [
            JSStructuredCloneNode.view(.typedArray(.uint8), buffer: 1, byteOffset: 0, byteLength: 0),
            .view(.typedArray(.uint32), buffer: 0, byteOffset: 0, byteLength: 1),
            .view(.dataView, buffer: 0, byteOffset: 1, byteLength: Int.max),
        ] {
            let clone = JSStructuredClone(root: .reference(1), nodes: [.arrayBuffer([1]), node])
            #expect(throws: JSStructuredCloneError.invalidGraph) {
                try context.reconstructStructuredClone(clone)
            }
        }
    }
}
