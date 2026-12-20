extension Node {
    package var isText: Bool { tag == "#text" || tag == "#cdata-section" }
    package var isCharacterData: Bool { isText || tag == "#comment" || tag == "#processing-instruction" }

    /// HTML's rendered text fragment replaces each CR, LF or CRLF with one br.
    /// Slice the original code units so lone surrogates survive the conversion.
    package static func renderedTextFragment(_ text: DOMString) -> [Node] {
        guard text.utf16Count != 0 else { return [] }
        let units = text.utf16
        var children: [Node] = []
        var start = 0
        for index in units.indices where units[index] == 10 || units[index] == 13 {
            if index < start { continue }
            if start < index {
                children.append(Node(tag: "#text", domData: DOMString(utf16: Array(units[start..<index]))))
            }
            children.append(Node(tag: "br"))
            start = index + 1
            if units[index] == 13, start < units.count, units[start] == 10 { start += 1 }
        }
        if start == 0 { return [Node(tag: "#text", domData: text)] }
        if start < units.count {
            children.append(Node(tag: "#text", domData: DOMString(utf16: Array(units[start...]))))
        }
        return children
    }

    /// DOM §4.10 replace data: updates character data and adjusts live ranges
    /// at the exact offset rather than resetting offsets from 0.
    package func replaceData(offset: Int, count: Int, with replacement: DOMString) {
        let length = domData.utf16Count
        let clampedOffset = min(max(0, offset), length)
        let clampedCount = min(max(0, count), length - clampedOffset)
        suppressesRangeDataNotification = true
        domData = domData.replacing(clampedOffset..<(clampedOffset + clampedCount), with: replacement)
        suppressesRangeDataNotification = false
        notifyRangesDidReplaceData(
            offset: clampedOffset,
            count: clampedCount,
            replacementLength: replacement.utf16Count
        )
    }

    package func appendData(_ text: DOMString) {
        replaceData(offset: domData.utf16Count, count: 0, with: text)
    }

    /// DOM §4.11 splitText: splits a Text node at `offset` and updates live ranges.
    package func splitText(
        offset: Int,
        insertIntoParent: ((Node, Node, Node?) throws -> Void)? = nil
    ) throws -> Node {
        let length = domData.utf16Count
        guard offset >= 0, offset <= length else { throw DOMRangeError.indexSize }
        let count = length - offset
        let newData = domData.substring(offset..<length)
        let tail = Node(tag: "#text", domData: newData)
        tail.ownerDocument = ownerDocument
        if let parent = parent {
            let originalIndex = childIndex() ?? 0
            let next = nextSibling
            if let insertIntoParent {
                try insertIntoParent(tail, parent, next)
            } else {
                try parent.insertChildren([tail], at: .before(next))
            }
            if DOMRange.hasLiveRanges {
                var seen = Set<ObjectIdentifier>()
                var affected: [DOMRange] = []
                for (id, reg) in rangeRegistrations {
                    if let range = reg.range, seen.insert(id).inserted { affected.append(range) }
                }
                for (id, reg) in parent.rangeRegistrations {
                    if let range = reg.range, seen.insert(id).inserted { affected.append(range) }
                }
                for range in affected {
                    range.didSplitText(
                        original: self,
                        tail: tail,
                        at: offset,
                        parent: parent,
                        originalIndex: originalIndex
                    )
                }
            }
        }
        replaceData(offset: offset, count: count, with: "")
        return tail
    }

    package var wholeText: DOMString {
        guard let parent, let index = parent.children.firstIndex(where: { $0 === self }) else {
            return domData
        }
        var start = index
        while start > 0, parent.children[start - 1].isText { start -= 1 }
        var result = DOMString.Builder()
        for sibling in parent.children[start...] {
            guard sibling.isText else { break }
            result.append(sibling.domData)
        }
        return result.value
    }

    /// DOM §4.4. Append and remove one sibling at a time so observers see each
    /// intermediate value. Visit descendants in tree order, including nested runs.
    package func normalize(step: () throws -> Void) rethrows -> Bool {
        var changed = false
        var pending = [(self, 0)]
        while let (parent, index) = pending.popLast() {
            guard index < parent.children.count else { continue }
            try step()
            let node = parent.children[index]
            // Normalize only exclusive Text nodes. CDATA sections delimit runs.
            if node.tag != "#text" {
                pending.append((parent, index + 1))
                if !node.children.isEmpty { pending.append((node, 0)) }
                continue
            }
            if node.domData != "" {
                guard index > 0, parent.children[index - 1].tag == "#text" else {
                    pending.append((parent, index + 1))
                    continue
                }
                let target = parent.children[index - 1]
                let shift = target.domData.utf16Count
                target.appendData(node.domData)
                if DOMRange.hasLiveRanges {
                    var seen = Set<ObjectIdentifier>()
                    var affected: [DOMRange] = []
                    for (id, reg) in node.rangeRegistrations {
                        if let range = reg.range, seen.insert(id).inserted { affected.append(range) }
                    }
                    for (id, reg) in parent.rangeRegistrations {
                        if let range = reg.range, seen.insert(id).inserted { affected.append(range) }
                    }
                    for range in affected {
                        range.didNormalizeMerge(
                            mergedNode: node,
                            into: target,
                            offsetShift: shift,
                            parent: parent,
                            mergedIndex: index
                        )
                    }
                }
            }
            parent.remove(node)
            changed = true
            pending.append((parent, index))
        }
        return changed
    }
}
