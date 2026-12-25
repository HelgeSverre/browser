import DOM
import Foundation
import JavaScript

extension ScriptBridge {
    /// HTML §6.8: the members that describe editing and text input.
    func installEditingAttributes(on prototype: JSHostInterface) {
        let kind = WebInterface.webHTMLElement
        prototype.accessor(
            "contentEditable",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return .string(try wrappedElement(receiver, as: kind).editingState?.rawValue ?? "inherit")
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try wrappedElement(receiver, as: kind)
                let keyword = try context.string(value).asciiLowercased
                if keyword == "inherit" {
                    node.removeAttribute("contenteditable")
                } else {
                    guard let state = EditingState(rawValue: keyword) else {
                        throw JSHostException("SyntaxError", "'\(keyword)' is not a contentEditable value")
                    }
                    node.setAttribute("contenteditable", value: state.rawValue)
                }
                attributeDidChange("contenteditable", on: node)
            }
        )
        prototype.getter("isContentEditable") { [weak self] receiver in
            guard let self else { return .undefined }
            return .boolean(try wrappedElement(receiver, as: kind).isEditable)
        }
        prototype.accessor(
            "autocapitalize",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let node = try wrappedElement(receiver, as: kind)
                var hint = node["autocapitalize"]?.asciiLowercased ?? ""
                if hint.isEmpty, Self.capitalizationInheritors.contains(node.tag) {
                    hint = node.formOwner?["autocapitalize"]?.asciiLowercased ?? ""
                }
                return switch hint {
                case "", "characters", "words": .string(hint)
                case "off", "none": .string("none")
                default: .string("sentences")
                }
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try wrappedElement(receiver, as: kind)
                node.updateAttribute(QualifiedName("autocapitalize"), value: try context.domString(value))
                attributeDidChange("autocapitalize", on: node)
            }
        )
        prototype.accessor(
            "outerText",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return .domString(innerText(of: try wrappedElement(receiver, as: kind)))
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try wrappedElement(receiver, as: kind)
                let text: DOMString
                if case .null = value { text = "" } else { text = try context.domString(value) }
                try replaceWithText(node, text)
            }
        )
    }

    private func append(_ text: DOMString, to node: Node) {
        node.replaceData(offset: node.domData.utf16Count, count: 0, with: text)
        invalidateLayout(rendering: node)
    }

    private static let capitalizationInheritors: Set<String> = [
        "button", "fieldset", "input", "output", "select", "textarea",
    ]

    /// Replaces the element and joins the new text with the text nodes beside it.
    private func replaceWithText(_ node: Node, _ text: DOMString) throws {
        guard let parent = node.parent else {
            throw JSHostException("NoModificationAllowedError", "The element has no parent")
        }
        let siblings = parent.children
        guard let index = siblings.firstIndex(where: { $0 === node }) else { return }
        let previous = index > 0 ? siblings[index - 1] : nil
        let next = index + 1 < siblings.count ? siblings[index + 1] : nil
        var nodes = Node.renderedTextFragment(text)
        if nodes.isEmpty { nodes = [Node(tag: "#text", domData: "")] }
        try insertChildren(nodes, into: parent, at: .replace(node))
        if let next, next.tag == "#text", next.parent === parent, let last = next.previousSibling,
            last.tag == "#text"
        {
            append(next.domData, to: last)
            try removeNode(next)
        }
        if let previous, previous.tag == "#text", let first = previous.nextSibling, first.tag == "#text" {
            append(first.domData, to: previous)
            try removeNode(first)
        }
    }

    func installImagePlacement(on prototype: JSHostInterface) {
        // CSSOM View §8.
        for (name, axis) in [("x", \CGPoint.x), ("y", \CGPoint.y)] {
            prototype.getter(name) { [weak self] receiver in
                guard let self else { return .undefined }
                let node = try wrappedElement(receiver, as: .webHTMLImageElement)
                let position = clientGeometry?.box(for: node)?.pageOrigin ?? .zero
                return .number(position[keyPath: axis].rounded())
            }
        }
    }

    func reflectFetchPriority(on prototype: JSHostInterface, kind: WebInterface) {
        reflectKeywords("fetchPriority", ["high", "low"], missing: "auto", on: prototype, kind: kind)
    }

    /// The relations that a hyperlink or form acts on.
    static let linkRelations: Set<String> = ["noopener", "noreferrer", "opener"]

    func installRelationList(on prototype: JSHostInterface, kind: WebInterface, supported: Set<String>) {
        installTokenList("relList", attribute: "rel", supported: supported, on: prototype) {
            [weak self] in try self?.wrappedElement($0, as: kind)
        }
    }
}

/// The keywords of `contenteditable`.
private enum EditingState: String {
    case enabled = "true"
    case plainText = "plaintext-only"
    case disabled = "false"
}

extension Node {
    fileprivate var editingState: EditingState? {
        guard let value = self["contenteditable"]?.asciiLowercased else { return nil }
        return value.isEmpty ? .enabled : EditingState(rawValue: value)
    }

    /// An element without its own state follows the nearest ancestor that has one.
    var isEditable: Bool {
        if namespace == .html, nodeDocument?.designMode == true { return true }
        for ancestor in elementAncestors where ancestor.namespace == .html {
            if let state = ancestor.editingState { return state != .disabled }
        }
        return false
    }

    /// The `datalist` that supplies suggestions for this field.
    fileprivate var suggestions: Node? {
        guard !Self.typesWithoutSuggestions.contains(inputType),
            let id = attributeList[dom: QualifiedName("list")]
        else { return nil }
        let match = root(composed: false).elementByID(id)
        return match?.namespace == .html && match?.tag == "datalist" ? match : nil
    }

    private static let typesWithoutSuggestions: Set<String> = [
        "hidden", "password", "checkbox", "radio", "file", "submit", "image", "reset", "button",
    ]
}

extension ScriptBridge {
    func installSuggestions(on prototype: JSHostInterface) {
        prototype.getter("list") { [weak self] receiver in
            guard let self else { return .undefined }
            return wrap(try wrappedElement(receiver, as: .webHTMLInputElement).suggestions)
        }
    }
}
