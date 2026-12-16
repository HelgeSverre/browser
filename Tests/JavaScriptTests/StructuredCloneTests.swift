import Testing

@testable import JavaScript

@Suite("Structured JavaScript value cloning")
struct StructuredCloneTests {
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
    }
}
