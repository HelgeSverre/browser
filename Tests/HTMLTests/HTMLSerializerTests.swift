import DOM
import HTML
import Testing

@Suite struct HTMLSerializerTests {
    @Test func serializationLimitsAccountForExpandedBytesAndNesting() throws {
        let element = Node(tag: "p")
        element.textContent = "é&"
        #expect(try HTMLSerializer.serialize(element, includingElement: false, maximumBytes: 7) == "é&amp;")
        #expect(throws: HTMLSerializer.LimitExceeded.self) {
            try HTMLSerializer.serialize(element, includingElement: false, maximumBytes: 6)
        }

        element.children = Array(repeating: Node(tag: "#text"), count: 65_537)
        element.children.append(Node(tag: "#text", data: "end"))
        #expect(try HTMLSerializer.serialize(element, includingElement: false, maximumBytes: 3) == "end")

        // Direct DOM storage can bypass insertion validation.
        element.children = [element]
        defer { element.children.removeAll() }
        #expect(throws: HTMLSerializer.LimitExceeded.self) {
            try HTMLSerializer.serialize(element, includingElement: true, maximumBytes: .max)
        }
    }
}
