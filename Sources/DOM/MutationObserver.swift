import Foundation
import Synchronization

/// The mutation categories exposed by the DOM observer algorithms.
package enum DOMMutationType: String {
    case childList
    case attributes
    case characterData
}

/// A DOM-layer mutation. Delivery and JavaScript wrapping belong to the Web
/// layer, while nodes report structural and attribute changes here.
package struct DOMMutation {
    package let type: DOMMutationType
    package let target: Node
    package let attribute: QualifiedName?
    package var attributeName: String? { attribute?.localName }
    package var attributeNamespace: String? { attribute?.namespace }
    package let oldValue: DOMString?
    package let addedNodes: [Node]
    package let removedNodes: [Node]
    package let previousSibling: Node?
    package let nextSibling: Node?
    package let isAtomicMove: Bool

    package init(
        type: DOMMutationType,
        target: Node,
        attribute: QualifiedName? = nil,
        oldValue: DOMString? = nil,
        addedNodes: [Node] = [],
        removedNodes: [Node] = [],
        previousSibling: Node? = nil,
        nextSibling: Node? = nil,
        isAtomicMove: Bool = false
    ) {
        self.type = type
        self.target = target
        self.attribute = attribute
        self.oldValue = oldValue
        self.addedNodes = addedNodes
        self.removedNodes = removedNodes
        self.previousSibling = previousSibling
        self.nextSibling = nextSibling
        self.isAtomicMove = isAtomicMove
    }

    func setting(oldValue: DOMString?) -> Self {
        Self(
            type: type,
            target: target,
            attribute: attribute,
            oldValue: oldValue,
            addedNodes: addedNodes,
            removedNodes: removedNodes,
            previousSibling: previousSibling,
            nextSibling: nextSibling,
            isAtomicMove: isAtomicMove
        )
    }
}

/// The normalized `MutationObserverInit` selection used by a registration.
package struct DOMMutationObserverOptions {
    package var childList = false
    package var attributes = false
    package var characterData = false
    package var subtree = false
    package var attributeOldValue = false
    package var characterDataOldValue = false
    package var attributeFilter: Set<String>?

    package init(
        childList: Bool = false,
        attributes: Bool = false,
        characterData: Bool = false,
        subtree: Bool = false,
        attributeOldValue: Bool = false,
        characterDataOldValue: Bool = false,
        attributeFilter: Set<String>? = nil
    ) {
        self.childList = childList
        self.attributes = attributes
        self.characterData = characterData
        self.subtree = subtree
        self.attributeOldValue = attributeOldValue
        self.characterDataOldValue = characterDataOldValue
        self.attributeFilter = attributeFilter
    }
}

/// Implemented by a document realm. The DOM deliberately avoids JavaScript
/// types so mutation hooks remain useful to other embeddings.
package protocol DOMMutationObserver: AnyObject {
    func enqueueMutation(_ mutation: DOMMutation)
    func registerTransientMutationNode(_ node: Node)
}

/// A live target keeps its observer alive. The observer's node list is weak.
package final class DOMMutationRegistration {
    private static let liveCount = Atomic<Int>(0)
    static var hasObservers: Bool { liveCount.load(ordering: .relaxed) > 0 }
    let observer: any DOMMutationObserver
    package weak var target: Node?
    var options: DOMMutationObserverOptions
    let source: DOMMutationRegistration?

    init(
        observer: any DOMMutationObserver,
        target: Node,
        options: DOMMutationObserverOptions,
        source: DOMMutationRegistration? = nil
    ) {
        self.observer = observer
        self.target = target
        self.options = options
        self.source = source
        Self.liveCount.add(1, ordering: .relaxed)
    }

    deinit { Self.liveCount.subtract(1, ordering: .relaxed) }

    var isTransient: Bool { source != nil }
}

extension Node {
    /// Adds or updates this observer's ordinary registration for this node.
    package func observeMutations(
        _ observer: any DOMMutationObserver,
        options: DOMMutationObserverOptions
    ) -> (registration: DOMMutationRegistration, created: Bool) {
        if let registration = mutationRegistrations.first(where: {
            !$0.isTransient && $0.observer === observer
        }) {
            registration.options = options
            return (registration, false)
        }
        let registration = DOMMutationRegistration(observer: observer, target: self, options: options)
        mutationRegistrations.append(registration)
        return (registration, true)
    }

    package func removeMutationRegistration(_ registration: DOMMutationRegistration) {
        mutationRegistrations.removeAll { $0 === registration }
    }

    package func removeTransientMutationRegistrations(
        for observer: any DOMMutationObserver,
        source: DOMMutationRegistration? = nil
    ) {
        mutationRegistrations.removeAll {
            $0.isTransient && $0.observer === observer && (source == nil || $0.source === source)
        }
    }

    /// Preserves ancestor subtree registrations across a removal until their
    /// observer reaches the next delivery microtask.
    package func installTransientMutationRegistrations(from parent: Node) {
        guard DOMMutationRegistration.hasObservers else { return }
        var ancestor: Node? = parent
        while let current = ancestor {
            for registration in current.mutationRegistrations where registration.options.subtree {
                let observer = registration.observer
                let source = registration.source ?? registration
                guard !mutationRegistrations.contains(where: { $0.isTransient && $0.source === source })
                else {
                    continue
                }
                mutationRegistrations.append(
                    DOMMutationRegistration(
                        observer: observer,
                        target: self,
                        options: source.options,
                        source: source
                    )
                )
                observer.registerTransientMutationNode(self)
            }
            ancestor = current.parent
        }
    }

    package func queueMutation(_ makeMutation: @autoclosure () -> DOMMutation) {
        guard DOMMutationRegistration.hasObservers else { return }
        let mutation = makeMutation()
        var interested: [(observer: any DOMMutationObserver, oldValue: DOMString?)] = []
        var indexes: [ObjectIdentifier: Int] = [:]
        var ancestor: Node? = mutation.target
        while let current = ancestor {
            for registration in current.mutationRegistrations {
                guard mutationMatches(mutation, at: current, options: registration.options) else { continue }
                let observer = registration.observer
                let id = ObjectIdentifier(observer)
                let oldValue: DOMString? =
                    switch mutation.type {
                    case .attributes where registration.options.attributeOldValue: mutation.oldValue
                    case .characterData where registration.options.characterDataOldValue: mutation.oldValue
                    default: nil
                    }
                if let index = indexes[id] {
                    if let oldValue { interested[index].oldValue = oldValue }
                } else {
                    indexes[id] = interested.count
                    interested.append((observer, oldValue))
                }
            }
            ancestor = current.parent
        }
        for entry in interested {
            entry.observer.enqueueMutation(mutation.setting(oldValue: entry.oldValue))
        }
    }

    private func mutationMatches(
        _ mutation: DOMMutation,
        at registeredNode: Node,
        options: DOMMutationObserverOptions
    ) -> Bool {
        if registeredNode !== mutation.target && !options.subtree { return false }
        switch mutation.type {
        case .childList:
            return options.childList
        case .attributes:
            guard options.attributes else { return false }
            guard let filter = options.attributeFilter else { return true }
            return mutation.attributeNamespace == nil && filter.contains(mutation.attributeName ?? "")
        case .characterData:
            return options.characterData
        }
    }
}
