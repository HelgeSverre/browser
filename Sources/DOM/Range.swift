import Synchronization

/// Weak handle stored on a live range's boundary container nodes.
struct RangeRegistration {
    weak var range: DOMRange?
}

package enum DOMRangeError: String, Error {
    case invalidNodeType = "InvalidNodeTypeError"
    case indexSize = "IndexSizeError"
    case wrongDocument = "WrongDocumentError"
    case notSupported = "NotSupportedError"
    case hierarchyRequest = "HierarchyRequestError"
    case notFound = "NotFoundError"
    case invalidState = "InvalidStateError"
}

/// DOM §5.4. A boundary pair that does not track tree mutations.
package final class DOMStaticRange {
    package let startContainer: Node
    package let startOffset: Int
    package let endContainer: Node
    package let endOffset: Int

    package var collapsed: Bool {
        startContainer === endContainer && startOffset == endOffset
    }

    package init(
        startContainer: Node,
        startOffset: Int,
        endContainer: Node,
        endOffset: Int
    ) throws(DOMRangeError) {
        guard startContainer.tag != "#doctype", endContainer.tag != "#doctype" else {
            throw .invalidNodeType
        }
        self.startContainer = startContainer
        self.startOffset = startOffset
        self.endContainer = endContainer
        self.endOffset = endOffset
    }
}

/// DOM §5.5. A live range whose boundary points track insertions, removals and
/// character data edits in its tree.
package final class DOMRange {
    package struct BoundaryPoint {
        package var node: Node
        package var offset: Int

        package init(node: Node, offset: Int) {
            self.node = node
            self.offset = offset
        }
    }

    package enum CompareHow: UInt16 {
        case startToStart = 0
        case startToEnd = 1
        case endToEnd = 2
        case endToStart = 3
    }

    private static let liveCount = Atomic<Int>(0)
    static var hasLiveRanges: Bool { liveCount.load(ordering: .relaxed) > 0 }

    package private(set) var startContainer: Node
    package private(set) var startOffset: Int
    package private(set) var endContainer: Node
    package private(set) var endOffset: Int

    package var start: BoundaryPoint { BoundaryPoint(node: startContainer, offset: startOffset) }
    package var end: BoundaryPoint { BoundaryPoint(node: endContainer, offset: endOffset) }

    package var collapsed: Bool {
        startContainer === endContainer && startOffset == endOffset
    }

    package var root: Node { startContainer.root(composed: false) }

    package var commonAncestorContainer: Node {
        var container = startContainer
        while !container.contains(endContainer) {
            guard let parent = container.parent else { break }
            container = parent
        }
        return container
    }

    package init(document: Node) {
        startContainer = document
        startOffset = 0
        endContainer = document
        endOffset = 0
        Self.liveCount.add(1, ordering: .relaxed)
        register(on: document)
    }

    private init(startContainer: Node, startOffset: Int, endContainer: Node, endOffset: Int) {
        self.startContainer = startContainer
        self.startOffset = startOffset
        self.endContainer = endContainer
        self.endOffset = endOffset
        Self.liveCount.add(1, ordering: .relaxed)
        register(on: startContainer)
        if endContainer !== startContainer { register(on: endContainer) }
    }

    deinit {
        let id = ObjectIdentifier(self)
        startContainer.rangeRegistrations[id] = nil
        if endContainer !== startContainer {
            endContainer.rangeRegistrations[id] = nil
        }
        Self.liveCount.subtract(1, ordering: .relaxed)
    }

    private func register(on node: Node) {
        node.rangeRegistrations[ObjectIdentifier(self)] = RangeRegistration(range: self)
    }

    private func setBoundaries(startNode: Node, startOffset: Int, endNode: Node, endOffset: Int) {
        let id = ObjectIdentifier(self)
        let oldStart = self.startContainer
        let oldEnd = self.endContainer
        self.startContainer = startNode
        self.startOffset = startOffset
        self.endContainer = endNode
        self.endOffset = endOffset
        if oldStart !== startNode && oldStart !== endNode {
            oldStart.rangeRegistrations[id] = nil
        }
        if oldEnd !== startNode && oldEnd !== endNode && oldEnd !== oldStart {
            oldEnd.rangeRegistrations[id] = nil
        }
        if startNode !== oldStart && startNode !== oldEnd {
            register(on: startNode)
        }
        if endNode !== startNode && endNode !== oldStart && endNode !== oldEnd {
            register(on: endNode)
        }
    }

    private func setStartPoint(_ node: Node, _ offset: Int) {
        setBoundaries(startNode: node, startOffset: offset, endNode: endContainer, endOffset: endOffset)
    }

    private func setEndPoint(_ node: Node, _ offset: Int) {
        setBoundaries(startNode: startContainer, startOffset: startOffset, endNode: node, endOffset: offset)
    }

    // MARK: - Boundary comparison (DOM §5.2)

    /// Returns -1 if `a` is before `b`, 0 if equal, 1 if `a` is after `b`.
    /// Both points must share the same tree root.
    package static func comparePoints(_ a: BoundaryPoint, _ b: BoundaryPoint) -> Int {
        if a.node === b.node {
            if a.offset < b.offset { return -1 }
            if a.offset > b.offset { return 1 }
            return 0
        }
        let relation = DocumentPosition.Target(a.node).compare(to: DocumentPosition.Target(b.node))
        // `relation` describes `b` relative to `a`.
        if relation.contains(.preceding) {
            return -comparePoints(b, a)
        }
        if relation.contains(.containedBy) {
            // `a.node` is an ancestor of `b.node`. Find the direct child of `a.node` containing `b.node`.
            var child = b.node
            while let parent = child.parent, parent !== a.node {
                child = parent
            }
            if let index = child.childIndex(), index < a.offset { return 1 }
            return -1
        }
        return -1
    }

    private static func validateBoundary(_ node: Node, offset: Int) throws(DOMRangeError) {
        if node.tag == "#doctype" { throw .invalidNodeType }
        if offset < 0 || offset > node.domLength { throw .indexSize }
    }

    // MARK: - Boundary mutations (DOM §5.5)

    package func setStart(_ node: Node, _ offset: Int) throws(DOMRangeError) {
        try Self.validateBoundary(node, offset: offset)
        let bp = BoundaryPoint(node: node, offset: offset)
        if node.root(composed: false) !== root || Self.comparePoints(bp, end) > 0 {
            setBoundaries(startNode: node, startOffset: offset, endNode: node, endOffset: offset)
        } else {
            setStartPoint(node, offset)
        }
    }

    package func setEnd(_ node: Node, _ offset: Int) throws(DOMRangeError) {
        try Self.validateBoundary(node, offset: offset)
        let bp = BoundaryPoint(node: node, offset: offset)
        if node.root(composed: false) !== root || Self.comparePoints(bp, start) < 0 {
            setBoundaries(startNode: node, startOffset: offset, endNode: node, endOffset: offset)
        } else {
            setEndPoint(node, offset)
        }
    }

    package func setStartBefore(_ node: Node) throws(DOMRangeError) {
        guard let parent = node.parent, let index = node.childIndex() else { throw .invalidNodeType }
        try setStart(parent, index)
    }

    package func setStartAfter(_ node: Node) throws(DOMRangeError) {
        guard let parent = node.parent, let index = node.childIndex() else { throw .invalidNodeType }
        try setStart(parent, index + 1)
    }

    package func setEndBefore(_ node: Node) throws(DOMRangeError) {
        guard let parent = node.parent, let index = node.childIndex() else { throw .invalidNodeType }
        try setEnd(parent, index)
    }

    package func setEndAfter(_ node: Node) throws(DOMRangeError) {
        guard let parent = node.parent, let index = node.childIndex() else { throw .invalidNodeType }
        try setEnd(parent, index + 1)
    }

    package func collapse(toStart: Bool = false) {
        if toStart {
            setEndPoint(startContainer, startOffset)
        } else {
            setStartPoint(endContainer, endOffset)
        }
    }

    package func selectNode(_ node: Node) throws(DOMRangeError) {
        guard let parent = node.parent, let index = node.childIndex() else { throw .invalidNodeType }
        setBoundaries(startNode: parent, startOffset: index, endNode: parent, endOffset: index + 1)
    }

    package func selectNodeContents(_ node: Node) throws(DOMRangeError) {
        if node.tag == "#doctype" { throw .invalidNodeType }
        setBoundaries(startNode: node, startOffset: 0, endNode: node, endOffset: node.domLength)
    }

    package func compareBoundaryPoints(_ how: CompareHow, to sourceRange: DOMRange) throws(DOMRangeError)
        -> Int
    {
        guard root === sourceRange.root else { throw .wrongDocument }
        let thisPoint: BoundaryPoint
        let sourcePoint: BoundaryPoint
        switch how {
        case .startToStart:
            thisPoint = start
            sourcePoint = sourceRange.start
        case .startToEnd:
            thisPoint = end
            sourcePoint = sourceRange.start
        case .endToEnd:
            thisPoint = end
            sourcePoint = sourceRange.end
        case .endToStart:
            thisPoint = start
            sourcePoint = sourceRange.end
        }
        return Self.comparePoints(thisPoint, sourcePoint)
    }

    package func comparePoint(_ node: Node, _ offset: Int) throws(DOMRangeError) -> Int {
        guard node.root(composed: false) === root else { throw .wrongDocument }
        try Self.validateBoundary(node, offset: offset)
        let bp = BoundaryPoint(node: node, offset: offset)
        if Self.comparePoints(bp, start) < 0 { return -1 }
        if Self.comparePoints(bp, end) > 0 { return 1 }
        return 0
    }

    package func isPointInRange(_ node: Node, _ offset: Int) throws(DOMRangeError) -> Bool {
        guard node.root(composed: false) === root else { return false }
        try Self.validateBoundary(node, offset: offset)
        let bp = BoundaryPoint(node: node, offset: offset)
        return Self.comparePoints(bp, start) >= 0 && Self.comparePoints(bp, end) <= 0
    }

    package func intersectsNode(_ node: Node) -> Bool {
        guard node.root(composed: false) === root else { return false }
        guard let parent = node.parent, let index = node.childIndex() else { return true }
        let before = BoundaryPoint(node: parent, offset: index)
        let after = BoundaryPoint(node: parent, offset: index + 1)
        return Self.comparePoints(before, end) < 0 && Self.comparePoints(after, start) > 0
    }

    // MARK: - Containment (DOM §5.1)

    package func contains(_ node: Node) -> Bool {
        guard node.root(composed: false) === root else { return false }
        let before = BoundaryPoint(node: node, offset: 0)
        let after = BoundaryPoint(node: node, offset: node.domLength)
        return Self.comparePoints(before, start) > 0 && Self.comparePoints(after, end) < 0
    }

    package func partiallyContains(_ node: Node) -> Bool {
        node.contains(startContainer) != node.contains(endContainer)
    }

    private func directChildContaining(_ descendant: Node, in ancestor: Node) -> (node: Node, index: Int)? {
        var current = descendant
        while let parent = current.parent {
            if parent === ancestor {
                guard let index = ancestor.childIndex(of: current) else { return nil }
                return (current, index)
            }
            current = parent
        }
        return nil
    }

    /// Partition `ancestor.children` relative to this non-collapsed range in O(depth)
    /// instead of calling `comparePoints` on every child.
    private func boundaryPartition(in ancestor: Node) -> (
        firstPartial: Node?,
        containedRange: Range<Int>,
        lastPartial: Node?
    ) {
        let first =
            startContainer === ancestor ? nil : directChildContaining(startContainer, in: ancestor)
        let last =
            endContainer === ancestor ? nil : directChildContaining(endContainer, in: ancestor)
        let startIndex = first.map { $0.index + 1 } ?? startOffset
        let endIndex = last?.index ?? endOffset
        let clampedStart = min(max(0, startIndex), ancestor.children.count)
        let clampedEnd = min(max(clampedStart, endIndex), ancestor.children.count)
        return (first?.node, clampedStart..<clampedEnd, last?.node)
    }

    // MARK: - Content manipulation (DOM §5.5)

    package func deleteContents() {
        guard !collapsed else { return }
        let originalStartNode = startContainer
        let originalStartOffset = startOffset
        let originalEndNode = endContainer
        let originalEndOffset = endOffset

        if originalStartNode === originalEndNode && originalStartNode.isCharacterData {
            originalStartNode.replaceData(
                offset: originalStartOffset,
                count: originalEndOffset - originalStartOffset,
                with: ""
            )
            return
        }

        let ancestor = commonAncestorContainer
        let (firstPartial, containedRange, lastPartial) = boundaryPartition(in: ancestor)
        var nodesToRemove: [Node] = []
        if let firstPartial {
            var pending = Array(firstPartial.children.reversed())
            while let node = pending.popLast() {
                if contains(node) {
                    nodesToRemove.append(node)
                } else if partiallyContains(node) {
                    pending.append(contentsOf: node.children.reversed())
                }
            }
        }
        if !containedRange.isEmpty {
            nodesToRemove.append(contentsOf: ancestor.children[containedRange])
        }
        if let lastPartial {
            var pending = Array(lastPartial.children.reversed())
            while let node = pending.popLast() {
                if contains(node) {
                    nodesToRemove.append(node)
                } else if partiallyContains(node) {
                    pending.append(contentsOf: node.children.reversed())
                }
            }
        }

        let (newNode, newOffset) = collapseTarget(
            originalStartNode: originalStartNode,
            originalStartOffset: originalStartOffset,
            originalEndNode: originalEndNode
        )

        if originalStartNode.isCharacterData {
            originalStartNode.replaceData(
                offset: originalStartOffset,
                count: originalStartNode.domData.utf16Count - originalStartOffset,
                with: ""
            )
        }
        for node in nodesToRemove {
            node.parent?.remove(node)
        }
        if originalEndNode.isCharacterData {
            originalEndNode.replaceData(offset: 0, count: originalEndOffset, with: "")
        }
        setBoundaries(startNode: newNode, startOffset: newOffset, endNode: newNode, endOffset: newOffset)
    }

    package func extractContents(step: () throws -> Void = {}) throws -> Node {
        let fragment = Node.documentFragment()
        fragment.ownerDocument = startContainer.nodeDocument
        guard !collapsed else { return fragment }

        let originalStartNode = startContainer
        let originalStartOffset = startOffset
        let originalEndNode = endContainer
        let originalEndOffset = endOffset

        if originalStartNode === originalEndNode && originalStartNode.isCharacterData {
            let clone = try originalStartNode.clone(in: fragment.ownerDocument, subtree: false, step: step)
            clone.domData = originalStartNode.domData.substring(originalStartOffset..<originalEndOffset)
            fragment.append(clone)
            originalStartNode.replaceData(
                offset: originalStartOffset,
                count: originalEndOffset - originalStartOffset,
                with: ""
            )
            return fragment
        }

        let ancestor = commonAncestorContainer
        let (firstPartiallyContainedChild, containedRange, lastPartiallyContainedChild) =
            boundaryPartition(in: ancestor)
        let containedChildren =
            containedRange.isEmpty ? [] : Array(ancestor.children[containedRange])
        if containedChildren.contains(where: { $0.tag == "#doctype" }) {
            throw DOMRangeError.hierarchyRequest
        }

        let (newNode, newOffset) = collapseTarget(
            originalStartNode: originalStartNode,
            originalStartOffset: originalStartOffset,
            originalEndNode: originalEndNode
        )

        if let first = firstPartiallyContainedChild {
            if first.isCharacterData {
                let clone = try originalStartNode.clone(
                    in: fragment.ownerDocument,
                    subtree: false,
                    step: step
                )
                clone.domData = originalStartNode.domData.substring(
                    originalStartOffset..<originalStartNode.domData.utf16Count
                )
                fragment.append(clone)
                originalStartNode.replaceData(
                    offset: originalStartOffset,
                    count: originalStartNode.domData.utf16Count - originalStartOffset,
                    with: ""
                )
            } else {
                let clone = try first.clone(in: fragment.ownerDocument, subtree: false, step: step)
                fragment.append(clone)
                let subrange = DOMRange(
                    startContainer: originalStartNode,
                    startOffset: originalStartOffset,
                    endContainer: first,
                    endOffset: first.domLength
                )
                let subfragment = try subrange.extractContents(step: step)
                clone.append(subfragment)
            }
        }

        for child in containedChildren {
            fragment.append(child)
        }

        if let last = lastPartiallyContainedChild {
            if last.isCharacterData {
                let clone = try originalEndNode.clone(in: fragment.ownerDocument, subtree: false, step: step)
                clone.domData = originalEndNode.domData.substring(0..<originalEndOffset)
                fragment.append(clone)
                originalEndNode.replaceData(offset: 0, count: originalEndOffset, with: "")
            } else {
                let clone = try last.clone(in: fragment.ownerDocument, subtree: false, step: step)
                fragment.append(clone)
                let subrange = DOMRange(
                    startContainer: last,
                    startOffset: 0,
                    endContainer: originalEndNode,
                    endOffset: originalEndOffset
                )
                let subfragment = try subrange.extractContents(step: step)
                clone.append(subfragment)
            }
        }

        setBoundaries(startNode: newNode, startOffset: newOffset, endNode: newNode, endOffset: newOffset)
        return fragment
    }

    package func cloneContents(step: () throws -> Void = {}) throws -> Node {
        let fragment = Node.documentFragment()
        fragment.ownerDocument = startContainer.nodeDocument
        guard !collapsed else { return fragment }

        let originalStartNode = startContainer
        let originalStartOffset = startOffset
        let originalEndNode = endContainer
        let originalEndOffset = endOffset

        if originalStartNode === originalEndNode && originalStartNode.isCharacterData {
            let clone = try originalStartNode.clone(in: fragment.ownerDocument, subtree: false, step: step)
            clone.domData = originalStartNode.domData.substring(originalStartOffset..<originalEndOffset)
            fragment.appendClonedChild(clone)
            return fragment
        }

        let ancestor = commonAncestorContainer
        let (firstPartiallyContainedChild, containedRange, lastPartiallyContainedChild) =
            boundaryPartition(in: ancestor)
        let containedSlice = ancestor.children[containedRange]
        if containedSlice.contains(where: { $0.tag == "#doctype" }) {
            throw DOMRangeError.hierarchyRequest
        }

        if let first = firstPartiallyContainedChild {
            if first.isCharacterData {
                let clone = try originalStartNode.clone(
                    in: fragment.ownerDocument,
                    subtree: false,
                    step: step
                )
                clone.domData = originalStartNode.domData.substring(
                    originalStartOffset..<originalStartNode.domData.utf16Count
                )
                fragment.appendClonedChild(clone)
            } else {
                let clone = try first.clone(in: fragment.ownerDocument, subtree: false, step: step)
                fragment.appendClonedChild(clone)
                let subrange = DOMRange(
                    startContainer: originalStartNode,
                    startOffset: originalStartOffset,
                    endContainer: first,
                    endOffset: first.domLength
                )
                let subfragment = try subrange.cloneContents(step: step)
                clone.append(subfragment)
            }
        }

        for child in containedSlice {
            let clone = try child.clone(in: fragment.ownerDocument, subtree: true, step: step)
            fragment.appendClonedChild(clone)
        }

        if let last = lastPartiallyContainedChild {
            if last.isCharacterData {
                let clone = try originalEndNode.clone(in: fragment.ownerDocument, subtree: false, step: step)
                clone.domData = originalEndNode.domData.substring(0..<originalEndOffset)
                fragment.appendClonedChild(clone)
            } else {
                let clone = try last.clone(in: fragment.ownerDocument, subtree: false, step: step)
                fragment.appendClonedChild(clone)
                let subrange = DOMRange(
                    startContainer: last,
                    startOffset: 0,
                    endContainer: originalEndNode,
                    endOffset: originalEndOffset
                )
                let subfragment = try subrange.cloneContents(step: step)
                clone.append(subfragment)
            }
        }

        return fragment
    }

    /// DOM §5.5 insertNode. Uses `preInsert` callback when provided so ScriptBridge
    /// can run custom-element and script connection steps.
    package func insertNode(
        _ node: Node,
        preInsert: ((Node, Node, Node?) throws -> Void)? = nil
    ) throws {
        if startContainer.tag == "#processing-instruction" || startContainer.tag == "#comment"
            || (startContainer.isText && startContainer.parent == nil) || startContainer === node
        {
            throw DOMRangeError.hierarchyRequest
        }
        var referenceNode: Node?
        if startContainer.isText {
            referenceNode = startContainer
        } else if startOffset < startContainer.children.count {
            referenceNode = startContainer.children[startOffset]
        }
        let parent = referenceNode?.parent ?? startContainer
        do {
            try parent.validatePreInsertion(node, before: referenceNode)
        } catch .hierarchyRequest {
            throw DOMRangeError.hierarchyRequest
        } catch .notFound {
            throw DOMRangeError.notFound
        }

        let wasCollapsed = collapsed
        if startContainer.isText {
            referenceNode = try startContainer.splitText(offset: startOffset)
        }
        if node === referenceNode {
            referenceNode = referenceNode?.nextSibling
        }
        if node.parent != nil {
            node.parent?.remove(node)
        }
        var newOffset = referenceNode?.childIndex() ?? parent.domLength
        newOffset += node.isDocumentFragment ? node.children.count : 1

        if let preInsert {
            try preInsert(node, parent, referenceNode)
        } else {
            do {
                try parent.insertChildren([node], at: .before(referenceNode))
            } catch .hierarchyRequest {
                throw DOMRangeError.hierarchyRequest
            } catch .notFound {
                throw DOMRangeError.notFound
            }
        }

        if wasCollapsed {
            setEndPoint(parent, newOffset)
        }
    }

    package func surroundContents(
        _ newParent: Node,
        step: () throws -> Void = {},
        preInsert: ((Node, Node, Node?) throws -> Void)? = nil
    ) throws {
        let ancestor = commonAncestorContainer
        var pending = Array(ancestor.children.reversed())
        while let node = pending.popLast() {
            if partiallyContains(node) {
                if !node.isText { throw DOMRangeError.invalidState }
            }
            if partiallyContains(node) {
                pending.append(contentsOf: node.children.reversed())
            }
        }
        if newParent.tag == "#document" || newParent.tag == "#doctype" || newParent.isDocumentFragment {
            throw DOMRangeError.invalidNodeType
        }
        let fragment = try extractContents(step: step)
        if !newParent.children.isEmpty {
            for child in newParent.children { newParent.remove(child) }
        }
        try insertNode(newParent, preInsert: preInsert)
        if let preInsert {
            try preInsert(fragment, newParent, nil)
        } else {
            do {
                try newParent.insertChildren([fragment], at: .before(nil))
            } catch .hierarchyRequest {
                throw DOMRangeError.hierarchyRequest
            } catch .notFound {
                throw DOMRangeError.notFound
            }
        }
        try selectNode(newParent)
    }

    package func cloneRange() -> DOMRange {
        DOMRange(
            startContainer: startContainer,
            startOffset: startOffset,
            endContainer: endContainer,
            endOffset: endOffset
        )
    }

    /// DOM §5.5 stringifier.
    package func domString() -> DOMString {
        if startContainer === endContainer && startContainer.isText {
            return startContainer.domData.substring(startOffset..<endOffset)
        }
        var result = DOMString.Builder()
        if startContainer.isText {
            result.append(startContainer.domData.substring(startOffset..<startContainer.domData.utf16Count))
        }
        let ancestor = commonAncestorContainer
        var pending = Array(ancestor.children.reversed())
        while let node = pending.popLast() {
            if contains(node) {
                if node.isText {
                    result.append(node.domData)
                } else if !node.children.isEmpty {
                    pending.append(contentsOf: node.children.reversed())
                }
            } else if partiallyContains(node) {
                pending.append(contentsOf: node.children.reversed())
            }
        }
        if endContainer.isText {
            result.append(endContainer.domData.substring(0..<endOffset))
        }
        return result.value
    }

    package var stringValue: String { domString().text }

    private func collapseTarget(
        originalStartNode: Node,
        originalStartOffset: Int,
        originalEndNode: Node
    ) -> (Node, Int) {
        if originalStartNode.contains(originalEndNode) {
            return (originalStartNode, originalStartOffset)
        }
        var referenceNode = originalStartNode
        while let parent = referenceNode.parent, !parent.contains(originalEndNode) {
            referenceNode = parent
        }
        return (referenceNode.parent!, (referenceNode.childIndex() ?? 0) + 1)
    }

    // MARK: - Live range mutation callbacks (DOM §4.2.3, §4.4, §4.10, §4.11)

    func didInsert(into parent: Node, at index: Int, count: Int) {
        guard count > 0 else { return }
        if startContainer === parent && startOffset > index {
            startOffset += count
        }
        if endContainer === parent && endOffset > index {
            endOffset += count
        }
    }

    func willRemoveChild(_ child: Node, from parent: Node, at index: Int) {
        var newStartNode = startContainer
        var newStartOffset = startOffset
        var newEndNode = endContainer
        var newEndOffset = endOffset

        if child.contains(startContainer) {
            newStartNode = parent
            newStartOffset = index
        } else if startContainer === parent && startOffset > index {
            newStartOffset -= 1
        }

        if child.contains(endContainer) {
            newEndNode = parent
            newEndOffset = index
        } else if endContainer === parent && endOffset > index {
            newEndOffset -= 1
        }

        setBoundaries(
            startNode: newStartNode,
            startOffset: newStartOffset,
            endNode: newEndNode,
            endOffset: newEndOffset
        )
    }

    func didReplaceData(on node: Node, offset: Int, count: Int, replacementLength: Int) {
        if startContainer === node {
            if startOffset > offset && startOffset <= offset + count {
                startOffset = offset
            } else if startOffset > offset + count {
                startOffset = startOffset + replacementLength - count
            }
        }
        if endContainer === node {
            if endOffset > offset && endOffset <= offset + count {
                endOffset = offset
            } else if endOffset > offset + count {
                endOffset = endOffset + replacementLength - count
            }
        }
    }

    func didSplitText(
        original: Node,
        tail: Node,
        at offset: Int,
        parent: Node,
        originalIndex: Int
    ) {
        var newStartNode = startContainer
        var newStartOffset = startOffset
        var newEndNode = endContainer
        var newEndOffset = endOffset

        if startContainer === original && startOffset > offset {
            newStartNode = tail
            newStartOffset = startOffset - offset
        } else if startContainer === parent && startOffset == originalIndex + 1 {
            newStartOffset = startOffset + 1
        }

        if endContainer === original && endOffset > offset {
            newEndNode = tail
            newEndOffset = endOffset - offset
        } else if endContainer === parent && endOffset == originalIndex + 1 {
            newEndOffset = endOffset + 1
        }

        setBoundaries(
            startNode: newStartNode,
            startOffset: newStartOffset,
            endNode: newEndNode,
            endOffset: newEndOffset
        )
    }

    func didNormalizeMerge(
        mergedNode: Node,
        into targetText: Node,
        offsetShift: Int,
        parent: Node,
        mergedIndex: Int
    ) {
        var newStartNode = startContainer
        var newStartOffset = startOffset
        var newEndNode = endContainer
        var newEndOffset = endOffset

        if startContainer === mergedNode {
            newStartNode = targetText
            newStartOffset = startOffset + offsetShift
        } else if startContainer === parent && startOffset == mergedIndex {
            newStartNode = targetText
            newStartOffset = offsetShift
        }

        if endContainer === mergedNode {
            newEndNode = targetText
            newEndOffset = endOffset + offsetShift
        } else if endContainer === parent && endOffset == mergedIndex {
            newEndNode = targetText
            newEndOffset = offsetShift
        }

        setBoundaries(
            startNode: newStartNode,
            startOffset: newStartOffset,
            endNode: newEndNode,
            endOffset: newEndOffset
        )
    }
}

extension Node {
    package var domLength: Int {
        if isCharacterData { return domData.utf16Count }
        if tag == "#doctype" { return 0 }
        return children.count
    }

    package func childIndex() -> Int? {
        parent?.children.firstIndex(where: { $0 === self })
    }

    func notifyRangesWillRemove(_ child: Node, at index: Int) {
        guard DOMRange.hasLiveRanges else { return }
        if rangeRegistrations.isEmpty && child.rangeRegistrations.isEmpty {
            let grandChildren = child.children
            if grandChildren.isEmpty { return }
            if grandChildren.count == 1,
                grandChildren[0].rangeRegistrations.isEmpty,
                grandChildren[0].children.isEmpty
            {
                return
            }
        }
        var affected: [DOMRange] = []
        var seen: Set<ObjectIdentifier>?

        func collect(from node: Node) {
            guard !node.rangeRegistrations.isEmpty else { return }
            if seen == nil { seen = Set<ObjectIdentifier>() }
            for (id, registration) in node.rangeRegistrations {
                if let range = registration.range, seen!.insert(id).inserted {
                    affected.append(range)
                }
            }
        }

        collect(from: self)
        collect(from: child)
        if !child.children.isEmpty {
            var pending = child.children
            while let node = pending.popLast() {
                collect(from: node)
                if !node.children.isEmpty { pending.append(contentsOf: node.children) }
            }
        }
        for range in affected {
            range.willRemoveChild(child, from: self, at: index)
        }
    }

    func notifyRangesDidInsert(at index: Int, count: Int) {
        guard count > 0, !rangeRegistrations.isEmpty else { return }
        let ranges = rangeRegistrations.values.compactMap(\.range)
        for range in ranges {
            range.didInsert(into: self, at: index, count: count)
        }
    }

    func notifyRangesDidReplaceData(offset: Int, count: Int, replacementLength: Int) {
        guard !rangeRegistrations.isEmpty else { return }
        let ranges = rangeRegistrations.values.compactMap(\.range)
        for range in ranges {
            range.didReplaceData(
                on: self,
                offset: offset,
                count: count,
                replacementLength: replacementLength
            )
        }
    }
}
