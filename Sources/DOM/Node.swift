/// The namespace associated with an element node.
public enum NodeNamespace: Sendable {
    case html
    case svg
    case mathML
}

/// A mutable node in an HTML document tree.
///
/// Nodes carry tree data and event listeners. CSS, layout, paint and JavaScript
/// state belong to their own layers and reference this model through stable DOM
/// APIs as those layers are introduced.
public final class Node: DOMEventTarget {
    public let tag: String
    public let namespace: NodeNamespace
    public var attributes: [String: String]
    public var children: [Node]
    public weak var parent: Node?
    package weak var documentWindow: DOMEventTarget?

    override func eventParent(for event: DOMEvent) -> DOMEventTarget? {
        if let parent { return parent }
        return event.type == "load" ? nil : documentWindow
    }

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

    /// The image used as the replaced content of an HTML element.
    package var imageSource: String? {
        guard namespace == .html else { return nil }
        let source: String? = switch tag {
        case "img": self["src"]
        case "input" where self["type"]?.lowercased() == "image": self["src"]
        case "object": objectImageSource
        case "video": self["poster"]
        default: nil
        }
        return source?.isEmpty == false ? source : nil
    }

    // Non-image object handlers are unavailable. Use the object's fallback subtree.
    private var objectImageSource: String? {
        guard let data = self["data"] else { return nil }
        if let type = self["type"], !type.isEmpty, !type.lowercased().hasPrefix("image/") { return nil }
        let header = data.prefix(11).lowercased()
        if header.hasPrefix("data:"), !header.hasPrefix("data:image/") { return nil }
        return data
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
