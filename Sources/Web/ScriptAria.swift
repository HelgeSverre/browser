import DOM
import JavaScript

/// WAI-ARIA §10. The ARIAMixin members of Element and ElementInternals. An
/// element reflects its content attributes. Internals hold defaults that the
/// accessibility tree uses where the element has no such attribute.
private enum AriaMember {
    static let strings = [
        "role", "ariaAtomic", "ariaAutoComplete", "ariaBrailleLabel", "ariaBrailleRoleDescription",
        "ariaBusy", "ariaChecked", "ariaColCount", "ariaColIndex", "ariaColIndexText", "ariaColSpan",
        "ariaCurrent", "ariaDescription", "ariaDisabled", "ariaExpanded", "ariaHasPopup", "ariaHidden",
        "ariaInvalid", "ariaKeyShortcuts", "ariaLabel", "ariaLevel", "ariaLive", "ariaModal",
        "ariaMultiLine", "ariaMultiSelectable", "ariaOrientation", "ariaPlaceholder", "ariaPosInSet",
        "ariaPressed", "ariaReadOnly", "ariaRelevant", "ariaRequired", "ariaRoleDescription",
        "ariaRowCount", "ariaRowIndex", "ariaRowIndexText", "ariaRowSpan", "ariaSelected", "ariaSetSize",
        "ariaSort", "ariaValueMax", "ariaValueMin", "ariaValueNow", "ariaValueText",
    ]
    static let elements = [
        "ariaControlsElements", "ariaDescribedByElements", "ariaDetailsElements",
        "ariaErrorMessageElements", "ariaFlowToElements", "ariaLabelledByElements", "ariaOwnsElements",
    ]

    static let stringSchema = JSLazyPropertySchema(strings.map { JSString($0) })
    static let stringAttributes = strings.map(attribute)
    static let elementAttributes = elements.map(attribute)
    /// Identifies the last array each getter returned.
    static let arraySlots = elements.map { JSHostSlot($0) }

    /// ariaLabelledByElements reflects aria-labelledby.
    static func attribute(_ member: String) -> String {
        guard member.hasPrefix("aria") else { return member }
        var name = member.dropFirst(4)
        for suffix in ["Elements", "Element"] where name.hasSuffix(suffix) {
            name = name.dropLast(suffix.count)
            break
        }
        return "aria-" + String(name).asciiLowercased
    }
}

extension ScriptBridge {
    func installAria(on interface: JSHostInterface) {
        installAriaMembers(
            on: interface,
            node: { [weak self] in try self?.wrappedElement(from: $0) },
            read: { node, attribute in node.attributeList[dom: QualifiedName(attribute)] },
            write: { [weak self] node, attribute, value in
                self?.changeAttribute(QualifiedName(attribute), on: node, to: value)
            },
            references: { node, attribute, single in
                single ? node.referencedElement(attribute).map { [$0] } : node.referencedElements(attribute)
            },
            refer: { [weak self] node, attribute, elements in
                self?.changeReferences(QualifiedName(attribute), on: node, to: elements)
            }
        )
    }

    func installAriaDefaults(
        on interface: JSHostInterface,
        node: @escaping (JSValue) throws -> Node?
    ) {
        installAriaMembers(
            on: interface,
            node: node,
            read: { node, attribute in node.customElementState?.ariaDefaults[attribute] },
            write: { node, attribute, value in
                node.requireCustomElementState().ariaDefaults[attribute] = value
            },
            references: { node, attribute, _ in node.defaultReferences(for: attribute) },
            refer: { node, attribute, elements in node.setDefaultReferences(elements, for: attribute) }
        )
    }

    /// Point an element reference attribute at `elements`. The content
    /// attribute cannot name them, so it becomes empty.
    func changeReferences(_ name: QualifiedName, on node: Node, to elements: [Node]?) {
        changeAttribute(name, on: node, to: elements == nil ? nil : "") {
            node.setExplicitReferences(elements, for: name.localName)
        }
    }

    private func installAriaMembers(
        on interface: JSHostInterface,
        node: @escaping (JSValue) throws -> Node?,
        read: @escaping (Node, String) -> DOMString?,
        write: @escaping (Node, String, DOMString?) -> Void,
        references: @escaping (Node, String, _ single: Bool) -> [Node]?,
        refer: @escaping (Node, String, [Node]?) -> Void
    ) {
        interface.lazyAccessors(
            schema: AriaMember.stringSchema,
            get: { index, receiver in
                guard let node = try node(receiver) else { return .undefined }
                return read(node, AriaMember.stringAttributes[index]).map(JSValue.domString) ?? .null
            },
            set: { [weak self] index, receiver, value in
                guard let self, let node = try node(receiver) else { return }
                let text: DOMString?
                switch value {
                case .null, .undefined: text = nil
                default: text = try context.domString(value)
                }
                write(node, AriaMember.stringAttributes[index], text)
            }
        )
        let descendant = AriaMember.attribute("ariaActiveDescendantElement")
        interface.accessor(
            "ariaActiveDescendantElement",
            get: { [weak self] receiver in
                guard let self, let node = try node(receiver) else { return .undefined }
                return wrap(references(node, descendant, true)?.first)
            },
            set: { [weak self] receiver, value in
                guard let self, let node = try node(receiver) else { return }
                refer(node, descendant, try nullableElement(value).map { [$0] })
            }
        )
        let freeze = context.objectFreeze()
        for (index, name) in AriaMember.elements.enumerated() {
            let attribute = AriaMember.elementAttributes[index]
            let cache = AriaMember.arraySlots[index]
            interface.accessor(
                name,
                get: { [weak self] receiver in
                    guard let self, let node = try node(receiver), case .object(let object) = receiver else {
                        return .undefined
                    }
                    guard let elements = references(node, attribute, false)?.map({ self.wrap($0) }) else {
                        cache[object] = nil
                        return .null
                    }
                    if let array = cache[object], try holds(array, exactly: elements) { return array }
                    let array = try context.invoke(
                        freeze.get(),
                        arguments: [context.makeArray(elements)]
                    )
                    cache[object] = array
                    return array
                },
                set: { [weak self] receiver, value in
                    guard let self, let node = try node(receiver) else { return }
                    switch value {
                    case .null, .undefined: refer(node, attribute, nil)
                    default:
                        var elements: [Node] = []
                        let iterable = try context.forEachIterable(value) {
                            elements.append(try self.wrappedElement(from: $0))
                        }
                        guard iterable else { throw JSError.type("Expected a sequence of elements") }
                        refer(node, attribute, elements)
                    }
                }
            )
        }
    }

    func nullableElement(_ value: JSValue) throws -> Node? {
        switch value {
        case .null, .undefined: nil
        default: try wrappedElement(from: value)
        }
    }

    /// The array is frozen, so reading it cannot run script.
    private func holds(_ array: JSValue, exactly elements: [JSValue]) throws -> Bool {
        guard try context.int32(context.property("length", of: array)) == elements.count else { return false }
        for (index, element) in elements.enumerated() {
            guard case .object(let expected) = element,
                case .object(let existing) = try context.property(String(index), of: array),
                expected === existing
            else { return false }
        }
        return true
    }
}
