import Foundation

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
    package let attributeName: String?
    package let oldValue: String?
    package let addedNodes: [Node]
    package let removedNodes: [Node]
    package let previousSibling: Node?
    package let nextSibling: Node?

    package init(
        type: DOMMutationType,
        target: Node,
        attributeName: String? = nil,
        oldValue: String? = nil,
        addedNodes: [Node] = [],
        removedNodes: [Node] = [],
        previousSibling: Node? = nil,
        nextSibling: Node? = nil
    ) {
        self.type = type
        self.target = target
        self.attributeName = attributeName
        self.oldValue = oldValue
        self.addedNodes = addedNodes
        self.removedNodes = removedNodes
        self.previousSibling = previousSibling
        self.nextSibling = nextSibling
    }

    func setting(oldValue: String?) -> Self {
        Self(
            type: type,
            target: target,
            attributeName: attributeName,
            oldValue: oldValue,
            addedNodes: addedNodes,
            removedNodes: removedNodes,
            previousSibling: previousSibling,
            nextSibling: nextSibling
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
    func retainTransientMutationNode(_ node: Node)
}

/// A registration is owned by its target node and refers weakly to its observer.
/// This keeps disconnected subtrees collectible when no script retains them.
package final class DOMMutationRegistration {
    weak var observer: (any DOMMutationObserver)?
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
    }

    var isTransient: Bool { source != nil }

    func belongs(to candidate: any DOMMutationObserver) -> Bool {
        guard let observer else { return false }
        return ObjectIdentifier(observer) == ObjectIdentifier(candidate)
    }
}

extension Node {
    /// Adds or updates this observer's ordinary registration for this node.
    package func observeMutations(
        _ observer: any DOMMutationObserver,
        options: DOMMutationObserverOptions
    ) -> (registration: DOMMutationRegistration, created: Bool) {
        pruneMutationRegistrations()
        if let registration = mutationRegistrations.first(where: {
            !$0.isTransient && $0.belongs(to: observer)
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

    package func removeMutationRegistrations(for observer: any DOMMutationObserver) {
        mutationRegistrations.removeAll { $0.observer == nil || $0.belongs(to: observer) }
    }

    package func removeTransientMutationRegistrations(for observer: any DOMMutationObserver) {
        mutationRegistrations.removeAll { $0.isTransient && ($0.observer == nil || $0.belongs(to: observer)) }
    }

    /// Preserves ancestor subtree registrations across a removal until their
    /// observer reaches the next delivery microtask.
    package func installTransientMutationRegistrations(from parent: Node) {
        var ancestor: Node? = parent
        while let current = ancestor {
            current.pruneMutationRegistrations()
            for registration in current.mutationRegistrations where registration.options.subtree {
                guard let observer = registration.observer else { continue }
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
                observer.retainTransientMutationNode(self)
            }
            ancestor = current.parent
        }
    }

    package func queueMutation(_ mutation: DOMMutation) {
        var interested: [(observer: any DOMMutationObserver, oldValue: String?)] = []
        var indexes: [ObjectIdentifier: Int] = [:]
        var ancestor: Node? = mutation.target
        while let current = ancestor {
            current.pruneMutationRegistrations()
            for registration in current.mutationRegistrations {
                guard let observer = registration.observer,
                    mutationMatches(mutation, at: current, options: registration.options)
                else { continue }
                let id = ObjectIdentifier(observer)
                guard indexes[id] == nil else { continue }
                let oldValue: String? =
                    switch mutation.type {
                    case .attributes where registration.options.attributeOldValue: mutation.oldValue
                    case .characterData where registration.options.characterDataOldValue: mutation.oldValue
                    default: nil
                    }
                indexes[id] = interested.count
                interested.append((observer, oldValue))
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
            return options.attributeFilter?.contains(mutation.attributeName ?? "") ?? true
        case .characterData:
            return options.characterData
        }
    }

    private func pruneMutationRegistrations() {
        mutationRegistrations.removeAll { $0.observer == nil }
    }
}
