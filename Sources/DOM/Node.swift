/// The namespace associated with an element node.
public enum NodeNamespace: Sendable {
    case html
    case svg
    case mathML
}

/// A mutable node in an HTML document tree.
///
/// Nodes deliberately carry only tree data. CSS, layout, paint and JavaScript
/// state belong to their own layers and reference this model through stable DOM
/// APIs as those layers are introduced.
public final class Node {
    public let tag: String
    public let namespace: NodeNamespace
    public var attributes: [String: String]
    public var children: [Node]
    public weak var parent: Node?

    /// Character data for text and comment nodes.
    public var data: String

    public init(
        tag: String,
        namespace: NodeNamespace = .html,
        attributes: [String: String] = [:],
        data: String = ""
    ) {
        self.tag = tag
        self.namespace = namespace
        self.attributes = attributes
        self.children = []
        self.data = data
    }

    public subscript(attribute: String) -> String? {
        attributes[attribute.lowercased()]
    }

    public func append(_ child: Node) {
        // A node cannot become its own descendant. Rejecting the mutation keeps
        // traversal, layout and lifetime management finite even for callers
        // outside the parser.
        var ancestor: Node? = self
        while let current = ancestor {
            if current === child { return }
            ancestor = current.parent
        }
        if let oldParent = child.parent {
            oldParent.children.removeAll { $0 === child }
        }
        child.parent = self
        children.append(child)
    }

    /// The concatenated text descendants. Setting it replaces existing children
    /// with one text node, matching the useful DOM-facing `textContent` shape.
    public var textContent: String {
        get {
            if tag == "#text" || tag == "#comment" {
                return data
            }
            return children.lazy
                .filter { $0.tag != "#comment" }
                .map(\.textContent)
                .joined()
        }
        set {
            if tag == "#text" || tag == "#comment" {
                data = newValue
                return
            }
            children.forEach { $0.parent = nil }
            children.removeAll(keepingCapacity: true)
            if !newValue.isEmpty {
                append(Node(tag: "#text", data: newValue))
            }
        }
    }

    /// Every descendant in document order, excluding this node.
    public var descendants: [Node] {
        var result: [Node] = []
        var pending = Array(children.reversed())
        while let node = pending.popLast() {
            result.append(node)
            pending.append(contentsOf: node.children.reversed())
        }
        return result
    }
}
