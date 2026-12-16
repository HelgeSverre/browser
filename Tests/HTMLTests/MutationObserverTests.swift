import DOM
import Testing

@Suite("DOM mutation hooks")
struct MutationObserverTests {
    @Test func childListsAttributesAndCharacterDataHonorObserverOptions() {
        let root = Node(tag: "root")
        let child = Node(tag: "child")
        let text = Node(tag: "#text", data: "before")
        child.append(text)
        let observer = CapturingMutationObserver()
        defer { observer.records.removeAll() }
        let options = DOMMutationObserverOptions(
            childList: true,
            attributes: true,
            characterData: true,
            subtree: true,
            attributeOldValue: true,
            characterDataOldValue: true,
            attributeFilter: ["tone"]
        )
        _ = root.observeMutations(observer, options: options)

        root.append(child)
        child.setAttribute("tone", value: "warm")
        child.setAttribute("ignored", value: "value")
        _ = text.observeMutations(observer, options: .init(characterData: true))
        text.data = "after"

        #expect(observer.records.map(\.type) == [.childList, .attributes, .characterData])
        #expect(observer.records[0].target === root)
        #expect(observer.records[0].addedNodes.count == 1)
        #expect(observer.records[0].addedNodes.first === child)
        #expect(observer.records[1].attributeName == "tone")
        #expect(observer.records[1].oldValue == nil)
        #expect(observer.records[2].target === text)
        #expect(observer.records[2].oldValue == "before")
        #expect(observer.deliveryRequests == 3)
    }

    @Test func removalKeepsSubtreeObservationUntilTheNextDelivery() {
        let root = Node(tag: "root")
        let branch = Node(tag: "branch")
        let text = Node(tag: "#text", data: "one")
        branch.append(text)
        root.append(branch)
        let observer = CapturingMutationObserver()
        defer { observer.records.removeAll() }
        _ = root.observeMutations(
            observer,
            options: .init(childList: true, characterData: true, subtree: true)
        )

        #expect(root.remove(branch))
        text.data = "two"
        #expect(observer.records.map(\.type) == [.childList, .characterData])

        branch.removeTransientMutationRegistrations(for: observer)
        text.data = "three"
        #expect(observer.records.map(\.type) == [.childList, .characterData])
    }
}

private final class CapturingMutationObserver: DOMMutationObserver {
    var records: [DOMMutation] = []
    var deliveryRequests = 0
    var transientNodes: [Node] = []

    func enqueueMutation(_ mutation: DOMMutation) {
        records.append(mutation)
        deliveryRequests += 1
    }

    func registerTransientMutationNode(_ node: Node) {
        transientNodes.append(node)
    }
}
