import DOM

/// The page has already built the rest of the tree. Remember the first
/// following sibling in each open ancestor so writes can close elements
/// without replacing existing nodes or appending after later markup.
final class InsertionPoint {
    private struct Boundary {
        let next: Node
        let trailingCount: Int
    }

    private var boundaries: [ObjectIdentifier: Boundary] = [:]
    private let body: Node?
    let completed: (Node) -> Void

    init(after script: Node, ancestors: [Node], completed: @escaping (Node) -> Void) {
        self.completed = completed
        body = ancestors.first { $0.tag == "html" }?.children.first { $0.tag == "body" }
        var child = script
        for parent in ancestors.reversed() {
            if let index = parent.children.firstIndex(where: { $0 === child }) {
                remember(parent, at: index + 1)
            }
            child = parent
        }
        if let body, !ancestors.contains(where: { $0 === body }) {
            remember(body, at: 0)
        }
    }

    /// Once a write starts the body, the following head siblings are also
    /// parsed in the body. Keep those original nodes in source order.
    func openBody(after head: Node) -> Node? {
        guard let body, let parent = head.parent, body.parent === parent,
            let start = index(in: head)
        else { return body }
        let following = head.children[start...]
        head.children.removeSubrange(start...)
        for node in following { node.parent = body }
        body.children.insert(contentsOf: following, at: 0)
        remember(body, at: 0)
        return body
    }

    private func remember(_ parent: Node, at index: Int) {
        guard parent.children.indices.contains(index) else { return }
        boundaries[ObjectIdentifier(parent)] = Boundary(
            next: parent.children[index],
            trailingCount: parent.children.count - index
        )
    }

    func index(in parent: Node) -> Int? {
        guard let boundary = boundaries[ObjectIdentifier(parent)] else { return nil }
        let index = parent.children.count - boundary.trailingCount
        if index >= 0, parent.children[index] === boundary.next { return index }
        // A script may have moved or removed the following sibling.
        return parent.children.firstIndex { $0 === boundary.next }
    }
}

package final class ParserInsertion {
    private let builder: Builder
    private var tokenizer = Tokenizer("", scriptingEnabled: true)

    package init?(after script: Node, in document: Node, completed: @escaping (Node) -> Void) {
        var ancestors: [Node] = []
        var parent = script.parent
        while let node = parent {
            ancestors.append(node)
            parent = node.parent
        }
        guard ancestors.last === document else { return nil }
        ancestors.reverse()
        let point = InsertionPoint(after: script, ancestors: ancestors, completed: completed)
        builder = Builder(insertion: point, ancestors: ancestors)
    }

    package var pendingBytes: Int { tokenizer.pendingBytes }

    package func write(_ source: String, final: Bool = false) {
        var stream = tokenizer
        tokenizer = Tokenizer("", scriptingEnabled: true)
        stream.feed(source, final: final) { batch in
            for token in batch { builder.consume(token) }
            defer { tokenizer = Tokenizer("", scriptingEnabled: true) }
            return tokenizer
        }
        tokenizer = stream
    }
}
