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
    package static let maximumTreeDepth = 128

    public let tag: String
    public let namespace: NodeNamespace
    public var attributes: [String: String]
    public var children: [Node]
    public weak var parent: Node?
    package var mutationRegistrations: [DOMMutationRegistration] = []
    package var userActionState: UserActionState = []
    package weak var documentWindow: DOMEventTarget?

    override func eventParent(for event: DOMEvent) -> DOMEventTarget? {
        if let parent { return parent }
        return event.type == "load" ? nil : documentWindow
    }

    /// Character data for text and comment nodes.
    public var data: String {
        didSet {
            guard oldValue != data else { return }
            queueMutation(
                DOMMutation(type: .characterData, target: self, oldValue: oldValue)
            )
        }
    }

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
        attributes[attribute.asciiLowercased]
    }

    /// The image used as the replaced content of an HTML element.
    package var imageSource: String? {
        guard namespace == .html else { return nil }
        let source: String? =
            switch tag {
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

    /// Web-facing insertion checks happen before detaching the node. The HTML
    /// parser separately applies its tree-building and depth recovery rules.
    package func appendChild(_ child: Node) -> Bool {
        guard canAppendChild(child) else { return false }
        return append(child)
    }

    /// Validates a web-facing child insertion without changing either tree.
    /// ParentNode methods use this to reject all invalid arguments before the
    /// first child is moved or a text node is inserted.
    package func canAppendChild(_ child: Node) -> Bool {
        guard child.tag != "#document" else { return false }
        if tag == "#document" {
            guard child.tag != "#text",
                child.tag == "#comment" || !children.contains(where: { !$0.tag.hasPrefix("#") })
            else { return false }
        } else if tag.hasPrefix("#") {
            return false
        }
        var remaining = Self.maximumTreeDepth
        var parent: Node? = self
        while let node = parent {
            remaining -= 1
            if node === child { return false }
            parent = node.parent
        }
        return child.fits(depth: remaining)
    }

    private func fits(depth: Int) -> Bool {
        depth > 0 && children.allSatisfy { $0.fits(depth: depth - 1) }
    }

    /// Appends a child, moving it from its prior parent when necessary.
    /// Returns false when the operation would introduce a tree cycle.
    @discardableResult
    public func append(_ child: Node) -> Bool {
        // A node cannot become its own descendant. Rejecting the mutation keeps
        // traversal, layout and lifetime management finite even for callers
        // outside the parser.
        var ancestor: Node? = self
        while let current = ancestor {
            if current === child { return false }
            ancestor = current.parent
        }
        if let oldParent = child.parent,
            let index = oldParent.children.firstIndex(where: { $0 === child })
        {
            let previous = index > 0 ? oldParent.children[index - 1] : nil
            let next = oldParent.children.indices.contains(index + 1) ? oldParent.children[index + 1] : nil
            child.installTransientMutationRegistrations(from: oldParent)
            oldParent.children.remove(at: index)
            child.parent = nil
            oldParent.queueMutation(
                DOMMutation(
                    type: .childList,
                    target: oldParent,
                    removedNodes: [child],
                    previousSibling: previous,
                    nextSibling: next
                )
            )
        }
        let previous = children.last
        child.parent = self
        children.append(child)
        queueMutation(
            DOMMutation(type: .childList, target: self, addedNodes: [child], previousSibling: previous)
        )
        return true
    }

    /// Removes an immediate child and clears its parent pointer.
    @discardableResult
    public func remove(_ child: Node) -> Bool {
        guard let index = children.firstIndex(where: { $0 === child }) else { return false }
        let previous = index > 0 ? children[index - 1] : nil
        let next = children.indices.contains(index + 1) ? children[index + 1] : nil
        child.installTransientMutationRegistrations(from: self)
        children.remove(at: index)
        child.parent = nil
        queueMutation(
            DOMMutation(
                type: .childList,
                target: self,
                removedNodes: [child],
                previousSibling: previous,
                nextSibling: next
            )
        )
        return true
    }

    // DOM §1.4 uses different character sets for HTML tag and attribute names.
    package static func htmlElement(named name: String) -> Node? {
        guard let first = name.utf8.first else { return nil }
        switch first {
        case 65...90, 97...122:
            guard !name.utf8.contains(where: invalidNameByte) else { return nil }
        case 58, 95, 128...255:
            guard
                name.utf8.dropFirst().allSatisfy({ byte in
                    switch byte {
                    case 45, 46, 48...58, 65...90, 95, 97...122, 128...255: true
                    default: false
                    }
                })
            else { return nil }
        default: return nil
        }
        return Node(tag: name.asciiLowercased)
    }

    private static func invalidNameByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 0, 9, 10, 12, 13, 32, 47, 62: true
        default: false
        }
    }

    @discardableResult
    package func setAttribute(_ name: String, value: String) -> Bool {
        guard !name.isEmpty, !name.utf8.contains(where: { $0 == 61 || Self.invalidNameByte($0) }) else {
            return false
        }
        let key = name.asciiLowercased
        let oldValue = attributes[key]
        attributes[key] = value
        queueMutation(
            DOMMutation(type: .attributes, target: self, attributeName: key, oldValue: oldValue)
        )
        return true
    }

    @discardableResult
    package func removeAttribute(_ name: String) -> Bool {
        let key = name.asciiLowercased
        guard let oldValue = attributes.removeValue(forKey: key) else { return false }
        queueMutation(
            DOMMutation(type: .attributes, target: self, attributeName: key, oldValue: oldValue)
        )
        return true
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
            let removed = children
            guard !removed.isEmpty || !newValue.isEmpty else { return }
            for child in removed {
                child.installTransientMutationRegistrations(from: self)
                child.parent = nil
            }
            children.removeAll(keepingCapacity: true)
            var added: [Node] = []
            if !newValue.isEmpty {
                let child = Node(tag: "#text", data: newValue)
                child.parent = self
                children.append(child)
                added = [child]
            }
            queueMutation(
                DOMMutation(type: .childList, target: self, addedNodes: added, removedNodes: removed)
            )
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

extension String {
    fileprivate var asciiLowercased: String {
        guard utf8.contains(where: { (65...90).contains($0) }) else { return self }
        return String(decoding: utf8.map { (65...90).contains($0) ? $0 + 32 : $0 }, as: UTF8.self)
    }
}
