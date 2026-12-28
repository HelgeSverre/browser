import Synchronization

/// DOM §4.4. Position of the argument relative to the receiver.
package struct DocumentPosition: OptionSet, Sendable {
    package let rawValue: UInt16
    package init(rawValue: UInt16) { self.rawValue = rawValue }

    package static let disconnected = Self(rawValue: 1)
    package static let preceding = Self(rawValue: 2)
    package static let following = Self(rawValue: 4)
    package static let contains = Self(rawValue: 8)
    package static let containedBy = Self(rawValue: 16)
    package static let implementationSpecific = Self(rawValue: 32)

    /// Attributes have identity even when detached. In a tree they come
    /// immediately after their owner, before its children.
    package struct Target {
        private let node: Node?
        private let attribute: QualifiedName?
        private let identity: ObjectIdentifier

        package init(_ node: Node) {
            self.node = node
            attribute = nil
            identity = ObjectIdentifier(node)
        }

        package init(attribute: QualifiedName, owner: Node?, identity: ObjectIdentifier) {
            self.node = owner
            self.attribute = attribute
            self.identity = identity
        }

        package func compare(to other: Self) -> DocumentPosition {
            if identity == other.identity { return [] }
            guard let a = node, let b = other.node, a.root(composed: false) === b.root(composed: false) else {
                // A stable, antisymmetric order for nodes in different trees.
                return [
                    .disconnected, .implementationSpecific,
                    other.identity < identity ? .preceding : .following,
                ]
            }
            if a === b {
                if attribute == nil { return [.following, .containedBy] }
                if other.attribute == nil { return [.preceding, .contains] }
                for entry in a.attributeList.entries {
                    if entry.name == attribute { return [.implementationSpecific, .following] }
                    if entry.name == other.attribute { return [.implementationSpecific, .preceding] }
                }
            }

            // Walk up to the two branches below the lowest common ancestor.
            // An ordinary parent chain stops at a shadow root.
            var left = a
            var right = b
            var difference = a.treeDepth - b.treeDepth
            while difference > 0, let parent = left.parent {
                left = parent
                difference -= 1
            }
            while difference < 0, let parent = right.parent {
                right = parent
                difference += 1
            }
            if left === right {
                if left === a { return attribute == nil ? [.following, .containedBy] : .following }
                return other.attribute == nil ? [.preceding, .contains] : .preceding
            }
            while let parent = left.parent, let otherParent = right.parent, parent !== otherParent {
                left = parent
                right = otherParent
            }
            let first = left.parent?.children.first { $0 === left || $0 === right }
            return first === left ? .following : .preceding
        }
    }
}

extension Node {
    fileprivate var treeDepth: Int {
        var depth = 0
        var ancestor = parent
        while let current = ancestor {
            depth += 1
            ancestor = current.parent
        }
        return depth
    }
}

package enum DOMTraversalFilterResult: UInt16 {
    case accept = 1
    case reject = 2
    case skip = 3
    case other = 0
}

package typealias DOMTraversalFilter = (Node) throws -> DOMTraversalFilterResult

struct NodeIteratorRegistration {
    weak var iterator: DOMNodeIterator?
}

/// DOM §6.1. The candidate moves independently until its filter accepts a node.
/// Removing a subtree adjusts both positions, even during a filter callback.
package final class DOMNodeIterator {
    private static let liveCount = Atomic<Int>(0)
    static var hasIterators: Bool { liveCount.load(ordering: .relaxed) > 0 }
    private struct Position {
        let node: Node
        let before: Bool

        func advanced(forward: Bool, within root: Node) -> Position? {
            if before == forward { return Position(node: node, before: !forward) }
            let next = forward ? node.following(within: root) : node.preceding(within: root)
            return next.map { Position(node: $0, before: !forward) }
        }

        func adjusted(removing removed: Node, within root: Node) -> Position {
            guard removed.contains(node) else { return self }
            if before, let next = removed.following(within: root, skippingChildren: true) {
                return Position(node: next, before: true)
            }
            return Position(node: removed.preceding(within: root) ?? root, before: false)
        }
    }

    private let root: Node
    private let filter: DOMTraversalFilter
    private var reference: Position
    private var candidate: Position?

    package var referenceNode: Node { reference.node }
    package var pointerBeforeReferenceNode: Bool { reference.before }

    package init(root: Node, filter: @escaping DOMTraversalFilter) {
        self.root = root
        self.filter = filter
        reference = Position(node: root, before: true)
        Self.liveCount.add(1, ordering: .relaxed)
        root.nodeIteratorRegistrations[ObjectIdentifier(self)] = NodeIteratorRegistration(iterator: self)
    }

    deinit {
        root.nodeIteratorRegistrations[ObjectIdentifier(self)] = nil
        Self.liveCount.subtract(1, ordering: .relaxed)
    }

    package func nextNode() throws -> Node? { try traverse(forward: true) }
    package func previousNode() throws -> Node? { try traverse(forward: false) }

    fileprivate func willRemove(_ child: Node) {
        reference = reference.adjusted(removing: child, within: root)
        candidate = candidate?.adjusted(removing: child, within: root)
    }

    private func traverse(forward: Bool) throws -> Node? {
        let outerCandidate = candidate
        defer { candidate = outerCandidate }
        candidate = reference
        while let next = candidate?.advanced(forward: forward, within: root) {
            candidate = next
            if try filter(next.node) == .accept, let candidate {
                reference = candidate
                return next.node
            }
        }
        return nil
    }
}

/// DOM §6.2. Walk the live tree and only change currentNode on success.
package final class DOMTreeWalker {
    private let root: Node
    private let filter: DOMTraversalFilter
    package var currentNode: Node

    package init(root: Node, filter: @escaping DOMTraversalFilter) {
        self.root = root
        self.filter = filter
        currentNode = root
    }

    private func select(_ node: Node) -> Node {
        currentNode = node
        return node
    }

    package func parentNode() throws -> Node? {
        var node = currentNode
        while node !== root, let parent = node.parent {
            if try filter(parent) == .accept { return select(parent) }
            node = parent
        }
        return nil
    }

    package func firstChild() throws -> Node? { try child(forward: true) }
    package func lastChild() throws -> Node? { try child(forward: false) }
    package func nextSibling() throws -> Node? { try sibling(forward: true) }
    package func previousSibling() throws -> Node? { try sibling(forward: false) }

    package func previousNode() throws -> Node? {
        var node = currentNode
        while node !== root {
            while let sibling = node.previousSibling {
                node = sibling
                var result = try filter(node)
                while result != .reject, let child = node.children.last {
                    node = child
                    result = try filter(node)
                }
                if result == .accept { return select(node) }
            }
            guard node !== root, let parent = node.parent else { return nil }
            if try filter(parent) == .accept { return select(parent) }
            node = parent
        }
        return nil
    }

    package func nextNode() throws -> Node? {
        var node = currentNode
        var result: DOMTraversalFilterResult = .accept
        while let next = node.following(within: root, skippingChildren: result == .reject) {
            result = try filter(next)
            if result == .accept { return select(next) }
            node = next
        }
        return nil
    }

    private func child(forward: Bool) throws -> Node? {
        var candidate = currentNode.child(forward: forward)
        while var node = candidate {
            let result = try filter(node)
            if result == .accept { return select(node) }
            if result == .skip, let child = node.child(forward: forward) {
                candidate = child
                continue
            }
            while true {
                if let sibling = node.sibling(forward: forward) {
                    candidate = sibling
                    break
                }
                guard let parent = node.parent, parent !== root, parent !== currentNode else { return nil }
                node = parent
            }
        }
        return nil
    }

    private func sibling(forward: Bool) throws -> Node? {
        var node = currentNode
        guard node !== root else { return nil }
        while true {
            var sibling = node.sibling(forward: forward)
            while let current = sibling {
                node = current
                let result = try filter(node)
                if result == .accept { return select(node) }
                let child = result == .reject ? nil : node.child(forward: forward)
                sibling = child ?? node.sibling(forward: forward)
            }
            guard let parent = node.parent, parent !== root else { return nil }
            node = parent
            if try filter(node) == .accept { return nil }
        }
    }
}

extension Node {
    package var nodeType: UInt32 {
        switch tag {
        case "#document": 9
        case "#doctype": 10
        case "#document-fragment": 11
        case "#text": 3
        case "#cdata-section": 4
        case "#processing-instruction": 7
        case "#comment": 8
        default: 1
        }
    }

    package var elementChildren: [Node] { children.filter(\.isElement) }
    package var firstElementChild: Node? { children.first(where: \.isElement) }
    package var lastElementChild: Node? { children.last(where: \.isElement) }
    package var childElementCount: Int { children.count(where: \.isElement) }

    package var previousSibling: Node? {
        guard let parent, let index = parent.childIndex(of: self), index > 0 else { return nil }
        return parent.children[index - 1]
    }
    package var nextSibling: Node? {
        guard let parent, let index = parent.childIndex(of: self) else { return nil }
        let next = index + 1
        return next < parent.children.count ? parent.children[next] : nil
    }
    package var previousElementSibling: Node? { sibling(forward: false, where: \.isElement) }
    package var nextElementSibling: Node? { sibling(forward: true, where: \.isElement) }

    fileprivate func sibling(forward: Bool, where matches: (Node) -> Bool = { _ in true }) -> Node? {
        guard let parent, let index = parent.childIndex(of: self) else {
            return nil
        }
        let siblings = parent.children
        return forward
            ? siblings[(index + 1)...].first(where: matches) : siblings[..<index].last(where: matches)
    }

    fileprivate func child(forward: Bool) -> Node? {
        forward ? children.first : children.last
    }

    fileprivate func following(within root: Node, skippingChildren: Bool = false) -> Node? {
        if !skippingChildren, let child = children.first { return child }
        var node: Node? = self
        while let current = node, current !== root {
            if let sibling = current.nextSibling { return sibling }
            node = current.parent
        }
        return nil
    }

    fileprivate func preceding(within root: Node) -> Node? {
        guard self !== root else { return nil }
        guard var node = previousSibling else { return parent }
        while let child = node.children.last { node = child }
        return node
    }

    /// DOM §4.4. Inclusive ancestry follows ordinary parents and stops at the tree root.
    package func contains(_ node: Node) -> Bool {
        var current: Node? = node
        while let candidate = current {
            if candidate === self { return true }
            current = candidate.parent
        }
        return false
    }

    /// DOM §4.4. Compare ordinary descendants in sibling order. Keep only the
    /// next child index per ancestor, even when a node has many children.
    package func isEqualNode(_ other: Node, step: () throws -> Void = {}) rethrows -> Bool {
        var pending = [(self, other, 0)]
        while let (a, b, index) = pending.popLast() {
            if index == 0 {
                if a === b { continue }
                try step()
                guard a.children.count == b.children.count, try a.hasEqualProperties(to: b, step: step)
                else { return false }
            }
            guard index < a.children.count else { continue }
            if index + 1 < a.children.count { pending.append((a, b, index + 1)) }
            pending.append((a.children[index], b.children[index], 0))
        }
        return true
    }

    private func hasEqualProperties(to other: Node, step: () throws -> Void) rethrows -> Bool {
        // DOM strings compare by code unit, without Swift's Unicode normalization.
        func same(_ lhs: String, _ rhs: String) -> Bool { lhs.utf8.elementsEqual(rhs.utf8) }
        guard same(tag, other.tag) else { return false }
        switch tag {
        case "#doctype":
            return domData == other.domData
                && (doctypeIdentifiers?.publicID ?? "") == (other.doctypeIdentifiers?.publicID ?? "")
                && (doctypeIdentifiers?.systemID ?? "") == (other.doctypeIdentifiers?.systemID ?? "")
        case "#processing-instruction":
            return same(processingInstructionTarget ?? "", other.processingInstructionTarget ?? "")
                && domData == other.domData
        case "#text", "#comment", "#cdata-section":
            return domData == other.domData
        case "#document-fragment":
            return (shadowOptions == nil) == (other.shadowOptions == nil)
        case "#document":
            return true
        default:
            guard same(namespace.uri ?? "", other.namespace.uri ?? ""),
                same(prefix ?? "", other.prefix ?? ""),
                attributeList.entries.count == other.attributeList.entries.count
            else { return false }
            for entry in attributeList.entries {
                try step()
                guard let match = other.attributeList.entry(named: entry.name),
                    same(entry.name.localName, match.name.localName),
                    same(entry.name.namespace ?? "", match.name.namespace ?? ""),
                    entry.domValue == match.domValue
                else { return false }
            }
            return true
        }
    }

    // Only iterators rooted strictly above the removed subtree can be affected.
    func prepareToRemove(_ child: Node) {
        guard DOMNodeIterator.hasIterators else { return }
        var ancestor: Node? = self
        while let current = ancestor {
            for registration in current.nodeIteratorRegistrations.values {
                registration.iterator?.willRemove(child)
            }
            ancestor = current.parent
        }
    }
}
