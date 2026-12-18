extension Node {
    package var isText: Bool { tag == "#text" || tag == "#cdata-section" }
    package var isCharacterData: Bool { isText || tag == "#comment" || tag == "#processing-instruction" }

    package func appendData(_ text: DOMString) {
        var result = DOMString.Builder()
        result.append(domData)
        result.append(text)
        domData = result.value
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
                parent.children[index - 1].appendData(node.domData)
            }
            parent.remove(node)
            changed = true
            pending.append((parent, index))
        }
        return changed
    }
}
