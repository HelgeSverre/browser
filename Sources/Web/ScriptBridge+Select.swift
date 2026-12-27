import DOM
import JavaScript

extension ScriptBridge {
    func installSelectionMembers(
        on prototype: JSHostInterface,
        kind: WebInterface,
        installFactory: Bool = true
    ) {
        func element(_ bridge: ScriptBridge, _ receiver: JSValue) throws -> Node {
            if kind == .webHTMLOptionsCollection {
                guard case .options(let select) = try CollectionSource.from(receiver).kind else {
                    throw JSError.type("Expected an HTMLOptionsCollection")
                }
                return select
            }
            return try bridge.wrappedElement(receiver, as: kind)
        }

        func property(
            _ name: String,
            get: @escaping (Node) -> JSValue,
            set: @escaping (JSContext, Node, JSValue) throws -> Void
        ) {
            prototype.accessor(
                name,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    return try get(element(self, receiver))
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    try set(context, element(self, receiver), value)
                    needsLayout = true
                }
            )
        }

        func boolean(_ name: String, attribute: String) {
            property(
                name,
                get: { .boolean($0[attribute] != nil) },
                set: { _, node, value in
                    if value.isTruthy {
                        node.setAttribute(attribute, value: "")
                    } else {
                        node.removeAttribute(attribute)
                    }
                }
            )
        }

        if kind != .webHTMLOptionsCollection { boolean("disabled", attribute: "disabled") }
        if kind == .webHTMLOptGroupElement { return }
        if kind == .webHTMLOptionElement {
            if installFactory { installOptionFactory(prototype.prototype) }
            boolean("defaultSelected", attribute: "selected")
            property(
                "selected",
                get: { .boolean($0.optionSelected) },
                set: { _, node, value in
                    node.optionSelected = value.isTruthy
                }
            )
            for name in ["value", "label"] {
                property(
                    name,
                    get: { .string($0[name] ?? $0.optionText) },
                    set: { context, node, value in
                        node.setAttribute(name, value: try context.string(value))
                    }
                )
            }
            property(
                "text",
                get: { .string($0.optionText) },
                set: { context, node, value in
                    node.textContent = try context.string(value)
                }
            )
            prototype.getter("index") { [weak self] receiver in
                guard let self else { return .undefined }
                return .number(Double(try element(self, receiver).optionIndex))
            }
            return
        }

        property(
            "selectedIndex",
            get: { .number(Double($0.selectedIndex)) },
            set: { context, node, value in
                node.selectedIndex = Int(try context.int32(value))
            }
        )
        property(
            "length",
            get: { .number(Double($0.options.count)) },
            set: { [weak self] context, select, value in
                let length = Int(UInt32(bitPattern: try context.int32(value)))
                try self?.setOptionsLength(length, on: select)
            }
        )
        prototype.method("add", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            try addOption(arguments, to: element(self, receiver))
            return .undefined
        }
        prototype.method("remove", length: kind == .webHTMLSelectElement ? 0 : 1) {
            [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let select = try element(self, receiver)
            if let value = arguments.first {
                if let option = try select.option(at: Int(context.int32(value))) { try removeNode(option) }
            } else if kind == .webHTMLSelectElement {
                try removeNode(select)
            } else {
                throw JSError.type("Missing option index")
            }
            return .undefined
        }
        guard kind == .webHTMLSelectElement else { return }
        prototype.method("showPicker", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let select = try element(self, receiver)
            guard !select.isDisabledFormControl else {
                throw JSHostException("InvalidStateError", "Cannot show picker for a disabled select")
            }
            guard windowDocument.consumeActivation(at: timers.now()) else {
                throw JSHostException("NotAllowedError", "showPicker() requires transient user activation")
            }
            openSelectPicker?(select)
            return .undefined
        }
        context.installArrayLikeIterator(on: prototype.prototype)
        boolean("multiple", attribute: "multiple")
        property(
            "value",
            get: { .string($0.selectValue) },
            set: { context, node, value in
                node.selectValue = try context.string(value)
            }
        )
        property(
            "size",
            get: { .number(Double($0.selectSize)) },
            set: { context, node, value in
                node.setAttribute("size", value: String(max(0, try context.int32(value))))
            }
        )
        prototype.method("item", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let select = try element(self, receiver)
            return try collectionItem(arguments) { select.options }
        }
        prototype.method("namedItem", length: 1) { [weak self] receiver, arguments in
            guard let self, let value = arguments.first else { throw JSError.type("Missing name") }
            let select = try element(self, receiver)
            return wrap(Self.namedItem(try context.string(value), nodes: select.options))
        }
        for name in ["options", "selectedOptions"] {
            let cache = JSHostSlot(name)
            prototype.getter(name) { [weak self] receiver in
                guard let self, case .object(let object) = receiver else {
                    throw JSError.type("Expected a select")
                }
                let select = try element(self, receiver)
                if let list = cache[object] { return list }
                let list: JSValue
                if name == "options" {
                    list = makeCollection(.options(select), owner: object) { select.options }
                } else {
                    list = makeCollection(owner: object) { select.options.filter(\.optionSelected) }
                }
                cache[object] = list
                return list
            }
        }
    }

    /// HTML §2.6.4.3. A numeric reference points into the flattened options
    /// list, but the actual insertion takes place in its immediate parent.
    private func addOption(_ arguments: [JSValue], to select: Node) throws {
        let child = try wrappedNode(from: arguments.first)
        guard child.htmlInterface == .webHTMLOptionElement || child.htmlInterface == .webHTMLOptGroupElement
        else { throw JSError.type("Expected an option or optgroup") }
        let reference: Node?
        switch arguments.dropFirst().first {
        case nil, .null?, .undefined?: reference = nil
        case let value?:
            if let node = try? wrappedElement(from: value), node.namespace == .html {
                // Validate hierarchy before reporting an invalid element reference.
                // Other overloads get the same cycle check from pre-insertion.
                guard !child.contains(select) else {
                    throw JSHostException("HierarchyRequestError", "Cannot insert an ancestor of the select")
                }
                guard node !== select, select.contains(node) else {
                    throw JSHostException("NotFoundError", "Reference is not a descendant of the select")
                }
                if node === child { return }
                reference = node
            } else {
                reference = try select.option(at: Int(context.int32(value)))
            }
        }
        try insertChildren([child], into: reference?.parent ?? select, at: .before(reference))
    }

    private func setOptionsLength(_ length: Int, on select: Node) throws {
        if length > select.options.count {
            // HTML specifies this threshold for the HTMLOptionsCollection length setter.
            guard length <= 100_000 else { return }
            try appendBlankOptions(length - select.options.count, to: select)
        } else {
            for option in select.options.dropFirst(length).reversed() {
                try context.hostIterationStep()
                try removeNode(option)
            }
        }
    }

    private func appendBlankOptions(_ count: Int, to select: Node) throws {
        // Insert as a batch, like appending the standard's temporary fragment.
        let blanks = try (0..<count).map { _ in
            try context.hostIterationStep()
            return Node(tag: "option")
        }
        try insertChildren(blanks, into: select, at: .before(nil))
    }

    func setOption(_ value: JSValue, at index: Int, on select: Node) throws {
        let current = select.option(at: index)
        switch value {
        case .null, .undefined:
            if let current { try removeNode(current) }
        default:
            let option = try wrappedElement(from: value)
            guard option.htmlInterface == .webHTMLOptionElement else {
                throw JSError.type("Expected an option")
            }
            if let current, let parent = current.parent {
                try insertChildren([option], into: parent, at: .replace(current))
            } else {
                if index > select.options.count {
                    try appendBlankOptions(index - select.options.count, to: select)
                }
                try insertChildren([option], into: select, at: .before(nil))
            }
        }
    }

    func installOptionFactory(_ prototype: JSObject) {
        context.installHostFactory("Option", prototype: prototype) { [weak self] arguments in
            guard let self else { return .undefined }
            let text: String
            switch arguments.first {
            case .none, .undefined?: text = ""
            case let input?: text = try context.string(input)
            }
            let node = Node(
                optionText: text,
                value: arguments.count > 1 ? try context.string(arguments[1]) : nil,
                defaultSelected: arguments.count > 2 && arguments[2].isTruthy,
                selected: arguments.count > 3 && arguments[3].isTruthy
            )
            return wrapNewNode(node)
        }
    }
}
