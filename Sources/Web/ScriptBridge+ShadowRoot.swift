import DOM
import JavaScript

extension ScriptBridge {
    func installShadowHost(on prototype: JSHostInterface) {
        prototype.getter("shadowRoot") { [weak self] receiver in
            guard let self, let root = try wrappedElement(from: receiver).shadowRoot,
                root.shadowOptions?.mode == .open
            else { return .null }
            return wrap(root)
        }
        prototype.method("attachShadow", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let host = try wrappedElement(from: receiver)
            let options = try shadowRootOptions(arguments.first)
            guard !customElements.disablesShadow(for: host), let root = host.attachShadow(options) else {
                throw JSHostException("NotSupportedError", "Cannot attach a shadow root to this element")
            }
            if isInRenderedDocument(host) { authorSheets(for: host).invalidate() }
            needsLayout = true
            return wrap(root)
        }
    }

    private func shadowRootOptions(_ value: JSValue?) throws -> ShadowRootOptions {
        guard let value, case .object = value else { throw JSError.type("Expected ShadowRootInit") }
        // Web IDL dictionary members are converted in lexicographic order,
        // before checking whether the element is already a shadow host.
        let clonable = try context.property("clonable", of: value).isTruthy
        let delegatesFocus = try context.property("delegatesFocus", of: value).isTruthy
        let mode = try context.string(context.property("mode", of: value))
        guard let mode = ShadowRootOptions.Mode(rawValue: mode) else {
            throw JSError.type("Invalid ShadowRoot mode")
        }
        var options = ShadowRootOptions(mode: mode)
        options.clonable = clonable
        options.delegatesFocus = delegatesFocus
        options.serializable = try context.property("serializable", of: value).isTruthy
        let slots = try context.property("slotAssignment", of: value)
        if case .undefined = slots { return options }
        guard let assignment = try ShadowRootOptions.SlotAssignment(rawValue: context.string(slots)) else {
            throw JSError.type("Invalid slot assignment mode")
        }
        options.slotAssignment = assignment
        return options
    }

    func installShadowRoot(on prototype: JSHostInterface) {
        prototype.getter("activeElement") { [weak self] receiver in
            guard let self else { return .null }
            let root = try wrappedNode(from: receiver)
            guard root.shadowOptions != nil else { throw JSError.type("Expected a ShadowRoot") }
            focus.reconcile()
            return wrap(focus.activeElement(in: root))
        }
        prototype.getter("host") { [weak self] receiver in
            guard let self else { return .undefined }
            let node = try wrappedNode(from: receiver)
            guard node.shadowOptions != nil else { throw JSError.type("Expected a ShadowRoot") }
            return wrap(node.documentFragmentHost)
        }

        func option(_ name: String, _ read: @escaping (ShadowRootOptions) -> JSValue) {
            prototype.getter(name) { [weak self] receiver in
                guard let options = try self?.wrappedNode(from: receiver).shadowOptions else {
                    throw JSError.type("Expected a ShadowRoot")
                }
                return read(options)
            }
        }
        option("mode") { .string($0.mode.rawValue) }
        option("slotAssignment") { .string($0.slotAssignment.rawValue) }
        option("delegatesFocus") { .boolean($0.delegatesFocus) }
        option("serializable") { .boolean($0.serializable) }
        option("clonable") { .boolean($0.clonable) }
        prototype.method("getAnimations", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let root = try wrappedNode(from: receiver)
            guard root.shadowOptions != nil else {
                throw JSError.type("Expected a ShadowRoot")
            }
            return try context.makeArray(animations.animations(for: .treeRoot(root)))
        }
        prototype.accessor(
            "innerHTML",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let root = try wrappedNode(from: receiver)
                guard root.shadowOptions != nil else { throw JSError.type("Expected a ShadowRoot") }
                return try serializeMarkup(of: root, includingElement: false)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let root = try wrappedNode(from: receiver)
                guard root.shadowOptions != nil, let host = root.documentFragmentHost else {
                    throw JSError.type("Expected a ShadowRoot")
                }
                let source = try trustedTypes.enforce(
                    .html,
                    sink: "ShadowRoot innerHTML",
                    value: value,
                    nullToEmpty: true
                )
                let fragment = parseInertHTML(source, fragmentContext: host)
                try insertChildren([fragment], into: root, at: .replaceAll)
            }
        )
        prototype.method("getHTML", length: 0) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let root = try wrappedNode(from: receiver)
            guard root.shadowOptions != nil else { throw JSError.type("Expected a ShadowRoot") }
            let options = try getHTMLOptions(arguments.first)
            return try serializeMarkup(
                of: root,
                includingElement: false,
                serializableShadowRoots: options.serializableShadowRoots,
                shadowRoots: options.shadowRoots
            )
        }
        prototype.method("setHTML", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let root = try wrappedNode(from: receiver)
            guard root.shadowOptions != nil, let host = root.documentFragmentHost else {
                throw JSError.type("Expected a ShadowRoot")
            }
            guard let first = arguments.first else {
                throw JSError.type("ShadowRoot.setHTML requires a markup string")
            }
            let source = try context.string(first)
            let config = try ScriptSanitizer.safeConfiguration(
                from: arguments.count > 1 ? arguments[1] : nil,
                in: context
            )
            let fragment = parseInertHTML(
                source,
                fragmentContext: host,
                allowDeclarativeShadowRoots: false
            )
            ScriptSanitizer.sanitizeSubtree(of: fragment, using: config)
            try insertChildren([fragment], into: root, at: .replaceAll)
            return .undefined
        }
        prototype.method("setHTMLUnsafe", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let root = try wrappedNode(from: receiver)
            guard root.shadowOptions != nil, let host = root.documentFragmentHost else {
                throw JSError.type("Expected a ShadowRoot")
            }
            guard let first = arguments.first else {
                throw JSError.type("ShadowRoot.setHTMLUnsafe requires a markup string")
            }
            let source = try trustedTypes.enforce(
                .html,
                sink: "ShadowRoot setHTMLUnsafe",
                value: first
            )
            let fragment = parseInertHTML(
                source,
                fragmentContext: host,
                allowDeclarativeShadowRoots: true
            )
            try insertChildren([fragment], into: root, at: .replaceAll)
            return .undefined
        }
        installHitTesting(on: prototype, shadow: true)
    }
}
