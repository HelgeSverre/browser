import DOM
import JavaScript

/// HTML §4.13. A window's default registry and autonomous element definitions.
final class CustomElements {
    private final class Definition {
        let name: String
        let constructor: JSObject
        var callbacks: [String: JSCallback] = [:]
        var observed: Set<String> = []
        var disablesShadow = false
        /// An entry becomes nil when super() has consumed the existing wrapper.
        var constructionStack: [JSObject?] = []

        init(_ name: String, _ constructor: JSObject) {
            self.name = name
            self.constructor = constructor
        }
    }

    private unowned let bridge: ScriptBridge
    private var context: JSContext { bridge.context }
    private let htmlConstructor: JSObject
    private var registry: JSObject?
    private var definitions: [String: Definition] = [:]
    private var constructors: [ObjectIdentifier: Definition] = [:]
    private var pending: [String: JSHostPromise] = [:]
    private var defining = false
    private var attempted = Set<ObjectIdentifier>()
    private var upgraded: [ObjectIdentifier: Definition] = [:]

    init(_ bridge: ScriptBridge) {
        self.bridge = bridge
        guard case .object(let constructor) = bridge.nodeInterfaces.html["constructor"] else {
            preconditionFailure("HTMLElement must be installed before its registry")
        }
        htmlConstructor = constructor
        let type = context.installHostInterface("CustomElementRegistry", configure: install)
        let instance = context.makeHostObject(prototype: type)
        registry = instance
        bridge.window.defineAccessor("customElements") { .object(instance) }
    }

    var object: JSValue { registry.map(JSValue.object) ?? .null }

    func forget(_ node: Node) {
        let id = ObjectIdentifier(node)
        attempted.remove(id)
        upgraded[id] = nil
    }

    func checkReceiver(_ receiver: JSValue) throws {
        guard case .object(let object) = receiver, object === registry else {
            throw JSError.type("Expected a CustomElementRegistry")
        }
    }

    private func name(_ arguments: [JSValue]) throws -> String {
        guard let first = arguments.first else { throw JSError.type("Missing custom element name") }
        return try context.string(first)
    }

    private func install(_ interface: JSHostInterface) {
        interface.method("define", length: 2) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            try checkReceiver(receiver)
            try define(arguments)
            return .undefined
        }
        interface.method("get", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            try checkReceiver(receiver)
            return try definitions[name(arguments)].map { .object($0.constructor) } ?? .undefined
        }
        interface.method("getName", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            try checkReceiver(receiver)
            guard case .object(let constructor) = arguments.first else {
                throw JSError.type("Expected a function")
            }
            _ = try context.callback(from: .object(constructor))
            return constructors[ObjectIdentifier(constructor)].map { .string($0.name) } ?? .null
        }
        interface.method("whenDefined", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            do {
                try checkReceiver(receiver)
                let key = try name(arguments)
                guard Node.isValidCustomElementName(key) else {
                    throw JSHostException("SyntaxError", "Invalid custom element name")
                }
                if let promise = pending[key] { return promise.value }
                let promise = try context.makePromise()
                if let definition = definitions[key] {
                    try context.resolve(promise, with: .object(definition.constructor))
                } else {
                    pending[key] = promise
                }
                return promise.value
            } catch {
                let promise = try context.makePromise()
                try context.reject(promise, because: error)
                return promise.value
            }
        }
        interface.method("upgrade", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            try checkReceiver(receiver)
            let root = try bridge.wrappedNode(from: arguments.first)
            upgradeSubtree(root)
            return .undefined
        }
    }

    private func define(_ arguments: [JSValue]) throws {
        guard arguments.count >= 2 else { throw JSError.type("Missing definition") }
        let key = try name(arguments)
        _ = try context.callback(from: arguments[1])
        var extends: String?
        if arguments.count > 2 {
            switch arguments[2] {
            case .null, .undefined: break
            case .object:
                let localName = try context.property("extends", of: arguments[2])
                switch localName {
                case .undefined: break
                default: extends = try context.string(localName)
                }
            default: throw JSError.type("Expected ElementDefinitionOptions")
            }
        }
        guard case .object(let constructor) = arguments[1], context.isConstructor(constructor) else {
            throw JSError.type("Expected a custom element constructor")
        }
        guard Node.isValidCustomElementName(key) else {
            throw JSHostException("SyntaxError", "Invalid custom element name")
        }
        let id = ObjectIdentifier(constructor)
        guard definitions[key] == nil, constructors[id] == nil, !defining else {
            throw JSHostException("NotSupportedError", "Duplicate or nested custom element definition")
        }
        guard extends == nil else {
            throw JSHostException("NotSupportedError", "Customized built-in elements are unsupported")
        }
        let definition = try readDefinition(key, constructor)
        definitions[key] = definition
        constructors[id] = definition
        let matches = candidates([bridge.document]).filter { $0.tag == key }
        if let promise = pending.removeValue(forKey: key) {
            try context.resolve(promise, with: .object(constructor))
        }
        for node in matches { upgrade(node) }
    }

    private func readDefinition(_ name: String, _ constructor: JSObject) throws -> Definition {
        defining = true
        defer { defining = false }
        let value = JSValue.object(constructor)
        let prototype = try context.property("prototype", of: value)
        guard case .object = prototype else { throw JSError.type("Expected an object prototype") }
        let definition = Definition(name, constructor)
        func callbacks(_ names: [String]) throws {
            for key in names {
                let callback = try context.property(key, of: prototype)
                if case .undefined = callback { continue }
                definition.callbacks[key] = try context.callback(from: callback)
            }
        }
        func strings(_ key: String) throws -> Set<String> {
            let input = try context.property(key, of: value)
            if case .undefined = input { return [] }
            var values = Set<String>()
            let iterable = try context.forEachIterable(input) { item in
                values.insert(try context.string(item))
            }
            guard iterable else { throw JSError.type("Expected an iterable for \(key)") }
            return values
        }
        try callbacks([
            "connectedCallback", "disconnectedCallback", "connectedMoveCallback",
            "adoptedCallback", "attributeChangedCallback",
        ])
        if definition.callbacks["attributeChangedCallback"] != nil {
            definition.observed = try strings("observedAttributes")
        }
        definition.disablesShadow = try strings("disabledFeatures").contains("shadow")
        if try context.property("formAssociated", of: value).isTruthy {
            try callbacks([
                "formAssociatedCallback", "formResetCallback", "formDisabledCallback",
                "formStateRestoreCallback",
            ])
        }
        return definition
    }

    func disablesShadow(for node: Node) -> Bool {
        node.ownerDocument === bridge.document && definitions[node.tag]?.disablesShadow == true
    }

    /// HTML §3.2.3. Construct a new host or adopt the wrapper being upgraded.
    func construct(_ target: JSObject) throws -> JSObject {
        guard target !== htmlConstructor, let definition = constructors[ObjectIdentifier(target)] else {
            throw JSError.type("Unregistered HTML element constructor")
        }
        let prototype: JSObject
        if case .object(let object) = try context.property("prototype", of: .object(target)) {
            prototype = object
        } else {
            prototype = bridge.nodeInterfaces.html
        }
        if let index = definition.constructionStack.indices.last {
            guard let instance = definition.constructionStack[index] else {
                throw JSError.type("Element already constructed")
            }
            try context.setPrototype(of: instance, to: prototype)
            definition.constructionStack[index] = nil
            return instance
        }
        let node = Node(tag: definition.name)
        let instance = context.makeHostObject(prototype: prototype)
        _ = bridge.wrapNewNode(node, using: instance)
        let id = ObjectIdentifier(node)
        attempted.insert(id)
        upgraded[id] = definition
        node.markCustomElementDefined()
        return instance
    }

    func create(_ node: Node) -> JSValue {
        guard !definitions.isEmpty, node.namespace == .html, node.ownerDocument === bridge.document,
            let definition = definitions[node.tag]
        else {
            return bridge.wrapNewNode(node)
        }
        do {
            let value = try context.construct(definition.constructor)
            let element = try bridge.wrappedElement(from: value)
            guard element.tag == node.tag, element.namespace == .html,
                element.ownerDocument === bridge.document,
                element.parent == nil, element.children.isEmpty, element.attributeList.entries.isEmpty
            else {
                throw JSHostException("NotSupportedError", "Invalid custom element constructor result")
            }
            element.prefix = node.prefix
            return value
        } catch {
            bridge.reportException(error)
            // DOM §4.9 creates a fresh failed element, distinct from any
            // partially initialized object the constructor may have exposed.
            let failed = bridge.wrapNewNode(
                node,
                using: context.makeHostObject(prototype: bridge.nodeInterfaces.unknownHTML)
            )
            attempted.insert(ObjectIdentifier(node))
            return failed
        }
    }

    /// Snapshot shadow-including tree order before any constructors run.
    private func candidates(_ roots: [Node]) -> [Node] {
        var result: [Node] = []
        Node.forEachShadowIncluding(roots) { node in
            if node.namespace == .html && definitions[node.tag] != nil { result.append(node) }
        }
        return result
    }

    func upgradeSubtree(_ root: Node) {
        guard !definitions.isEmpty else { return }
        for node in candidates([root]) { upgrade(node) }
    }

    private func upgrade(_ node: Node) {
        let id = ObjectIdentifier(node)
        guard node.ownerDocument === bridge.document, let definition = definitions[node.tag],
            attempted.insert(id).inserted,
            case .object(let wrapper) = bridge.wrap(node)
        else { return }
        let attributes = node.attributeList
        let connected = node.root(composed: true) === bridge.document
        do {
            if definition.disablesShadow && node.shadowRoot != nil {
                throw JSHostException("NotSupportedError", "Definition disables shadow trees")
            }
            definition.constructionStack.append(wrapper)
            defer { definition.constructionStack.removeLast() }
            guard case .object(let result) = try context.construct(definition.constructor),
                result === wrapper
            else { throw JSError.type("Constructor must return the upgraded element") }
            upgraded[id] = definition
            node.markCustomElementDefined()
        } catch {
            bridge.reportException(error)
            return
        }
        for entry in attributes.entries {
            attributeChanged(entry.name, on: node, from: nil, to: entry.domValue)
        }
        if connected { invoke("connectedCallback", on: node) }
    }

    func attributeChanged(_ name: QualifiedName, on node: Node, from old: DOMString?, to new: DOMString?) {
        guard upgraded[ObjectIdentifier(node)]?.observed.contains(name.localName) == true else { return }
        invoke(
            "attributeChangedCallback",
            on: node,
            arguments: [
                .string(name.localName), old.map(JSValue.domString) ?? .null,
                new.map(JSValue.domString) ?? .null, name.namespace.map(JSValue.string) ?? .null,
            ]
        )
    }

    private func invoke(_ name: String, on node: Node, arguments: [JSValue] = []) {
        guard let callback = upgraded[ObjectIdentifier(node)]?.callbacks[name] else { return }
        do {
            _ = try context.invokeCallback(callback, this: bridge.wrap(node), arguments: arguments)
        } catch {
            bridge.reportException(error)
        }
    }

    func removalReactions(_ node: Node) -> (() -> Void)? {
        guard !upgraded.isEmpty, node.root(composed: true) === bridge.document else { return nil }
        let removed = candidates([node])
        return { for element in removed { self.invoke("disconnectedCallback", on: element) } }
    }

    func moveReactions(_ node: Node, into parent: Node) -> (() -> Void)? {
        guard !upgraded.isEmpty, parent.root(composed: true) === bridge.document else { return nil }
        let moved = candidates([node])
        guard !moved.isEmpty else { return nil }
        return {
            for element in moved {
                guard let definition = self.upgraded[ObjectIdentifier(element)] else { continue }
                if definition.callbacks["connectedMoveCallback"] != nil {
                    self.invoke("connectedMoveCallback", on: element)
                } else {
                    self.invoke("disconnectedCallback", on: element)
                    self.invoke("connectedCallback", on: element)
                }
            }
        }
    }

    /// Capture fragment children before insertion. Failed insertions discard these reactions.
    func insertionReactions(_ children: [Node], into parent: Node, removing replaced: [Node]) -> (() -> Void)?
    {
        guard !definitions.isEmpty else { return nil }
        let connected = parent.root(composed: true) === bridge.document
        let incoming = children.flatMap { $0.isDocumentFragment ? $0.children : [$0] }
        var removed = incoming.filter { $0.root(composed: true) === bridge.document }
        if connected { removed += replaced }
        let disconnected = candidates(removed)
        let added = connected ? candidates(incoming) : []
        return {
            var seen = Set<ObjectIdentifier>()
            for element in disconnected where seen.insert(ObjectIdentifier(element)).inserted {
                self.invoke("disconnectedCallback", on: element)
            }
            seen.removeAll(keepingCapacity: true)
            for element in added where seen.insert(ObjectIdentifier(element)).inserted {
                if self.upgraded[ObjectIdentifier(element)] != nil {
                    self.invoke("connectedCallback", on: element)
                } else {
                    self.upgrade(element)
                }
            }
        }
    }
}
