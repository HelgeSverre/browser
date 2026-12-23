import Automation
import DOM
import Testing

@Suite("Automation core types")
struct AutomationCoreTests {
    @Test func jsonValueRoundTrip() throws {
        let value: JSONValue = [
            "id": 42,
            "method": "Page.navigate",
            "params": ["url": "https://example.org", "active": true, "extra": nil],
            "items": [1, 2.5, "three"],
        ]
        let decoded = try JSONValue.decode(try value.encodeData())
        #expect(decoded == value)
        #expect(decoded["id"]?.intValue == 42)
        #expect(decoded["params"]?["url"]?.stringValue == "https://example.org")
        #expect(decoded["items"]?[1]?.doubleValue == 2.5)
    }

    @Test func nodeRegistryAssignsStableWeakIDs() {
        let registry = NodeRegistry()
        let first = Node(tag: "div")
        let second = Node(tag: "button")
        let id1 = registry.id(for: first)
        let id2 = registry.id(for: second)
        #expect(id1 != id2)
        #expect(registry.id(for: first) == id1)
        #expect(registry.node(for: id1) === first)
        #expect(registry.node(for: id2) === second)
    }
}

/// What a client asked a mock backend to do with downloads.
struct ChosenDownloadBehavior: Equatable {
    let behavior: AutomationDownloadBehavior?
    let context: String?
}
