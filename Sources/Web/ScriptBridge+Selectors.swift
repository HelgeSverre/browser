import CSS
import DOM
import JavaScript

private final class NodeListSource {
    let nodes: () -> [Node]

    init(_ nodes: @escaping () -> [Node]) {
        self.nodes = nodes
    }

    static func from(_ receiver: JSValue) throws -> NodeListSource {
        guard case .object(let object) = receiver, let source = object.hostState as? NodeListSource else {
            throw JSError.type("Expected a NodeList")
        }
        return source
    }
}

struct CollectionInterfaces {
    let nodeList: JSObject
    let htmlCollection: JSObject
    let optionsCollection: JSObject

    init(_ bridge: ScriptBridge) {
        let context = bridge.context
        nodeList = context.installHostInterface("NodeList") { interface in
            interface.getter("length") { receiver in
                .number(Double(try NodeListSource.from(receiver).nodes().count))
            }
            interface.method("item", length: 1) { [weak bridge] receiver, arguments in
                let source = try NodeListSource.from(receiver)
                return try bridge?.collectionItem(arguments, nodes: source.nodes) ?? .null
            }
            context.installValueIterable(on: interface.prototype)
        }
        htmlCollection = context.installHostInterface("HTMLCollection")
        context.installArrayLikeIterator(on: htmlCollection)
        let options = WebInterface.webHTMLOptionsCollection
        optionsCollection = context.installHostInterface(options.rawValue, inheriting: htmlCollection) {
            bridge.installSelectionMembers(on: $0, kind: options)
        }
    }
}

extension ScriptBridge {
    func installParentSelectors(on prototype: JSHostInterface, for kind: ParentNodeKind) {
        prototype.method("querySelector", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let scope = try wrappedParent(receiver, as: kind)
            let selector = try selector(from: arguments)
            return wrap(scope.descendants.first { selector.matches($0, scope: scope) })
        }
        prototype.method("querySelectorAll", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let scope = try wrappedParent(receiver, as: kind)
            let selector = try selector(from: arguments)
            return makeStaticNodeList(scope.descendants.filter { selector.matches($0, scope: scope) })
        }
        guard kind != .element else { return }
        prototype.method("getElementById", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let scope = try wrappedParent(receiver, as: kind)
            guard let value = arguments.first else { throw JSError.type("Missing element ID") }
            let id = try context.string(value)
            guard !id.isEmpty else { return .null }
            return wrap(scope.descendants.first { $0.isElement && $0["id"] == id })
        }
    }

    func installElementCollections(on object: JSObject, scope: Node) {
        if scope.htmlInterface == .webHTMLSelectElement {
            installCollectionIndices(on: object, select: scope, nodes: { scope.options })
        }
        object.defineHostFunction("getElementsByTagName") { [weak self, weak scope] arguments in
            guard let self, let scope else { return .null }
            guard let name = arguments.first?.description else { throw JSError.type("Missing tag name") }
            let htmlName = name.asciiLowercased
            return makeCollection {
                scope.descendants.filter {
                    $0.isElement
                        && (name == "*" || $0.qualifiedName == ($0.namespace == .html ? htmlName : name))
                }
            }
        }
        object.defineHostFunction("getElementsByClassName") { [weak self, weak scope] arguments in
            guard let self, let scope else { return .null }
            guard let source = arguments.first?.description else { throw JSError.type("Missing class names") }
            let requested = classTokens(source)
            return makeCollection {
                guard !requested.isEmpty else { return [] }
                return scope.descendants.filter { node in
                    guard node.namespace == .html else { return false }
                    let classes = Set(classTokens(node["class"] ?? ""))
                    return requested.allSatisfy(classes.contains)
                }
            }
        }
    }

    func installElementSelectors(on prototype: JSHostInterface) {
        prototype.method("matches", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let scope = try wrappedElement(from: receiver)
            return .boolean(try selector(from: arguments).matches(scope, scope: scope))
        }
        prototype.method("closest", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let scope = try wrappedElement(from: receiver)
            let selector = try selector(from: arguments)
            var candidate: Node? = scope
            while let node = candidate {
                if selector.matches(node, scope: scope) { return self.wrap(node) }
                candidate = node.parent
            }
            return .null
        }
    }

    private func selector(from arguments: [JSValue]) throws -> ElementSelector {
        guard let value = arguments.first else { throw JSError.type("Missing selector") }
        let source = try context.string(value)
        guard let selector = ElementSelector(validating: source) else {
            throw JSHostException("SyntaxError", "Invalid selector")
        }
        return selector
    }

    func installWindowNames() {
        context.installGlobalNames(
            keys: { [weak self] in self?.documentNames.keys.sorted() ?? [] },
            value: { [weak self] name in
                guard let self, let matches = documentNames[name], let first = matches.first else {
                    return nil
                }
                if matches.count == 1 { return wrap(first) }
                return makeCollection { [weak self] in self?.documentNames[name] ?? [] }
            }
        )
    }

    private var documentNames: [String: [Node]] {
        if let cachedNames { return cachedNames }
        var names: [String: [Node]] = [:]
        for node in document.descendants where node.namespace == .html {
            let id = node["id"]
            if let id, !id.isEmpty { names[id, default: []].append(node) }
            if ["embed", "form", "img", "object"].contains(node.tag),
                let name = node["name"], !name.isEmpty, name != id
            {
                names[name, default: []].append(node)
            }
        }
        cachedNames = names
        return names
    }

    func collectionItem(_ arguments: [JSValue], nodes: () -> [Node]) throws -> JSValue {
        guard let value = arguments.first else { throw JSError.type("Missing index") }
        let index = Int(try context.int32(value))
        let entries = nodes()
        guard entries.indices.contains(index) else { return .null }
        return wrap(entries[index])
    }

    static func namedItem(_ key: String, nodes: [Node]) -> Node? {
        guard !key.isEmpty else { return nil }
        return nodes.first { $0["id"] == key || ($0.namespace == .html && $0["name"] == key) }
    }

    private func installCollectionIndices(
        on list: JSObject,
        named: Bool = false,
        select: Node? = nil,
        nodes: @escaping () -> [Node]
    ) {
        list.defineLiveProperties(
            setIndex: select.map { owner in
                { [weak self] index, value in
                    try self?.setOption(value, at: index, on: owner)
                }
            },
            keys: { [weak list] in
                let elements = nodes()
                var keys = elements.indices.map(String.init)
                guard named else { return keys }
                var seen = Set(keys)
                for node in elements {
                    for key in [node["id"], node.namespace == .html ? node["name"] : nil].compactMap({ $0 })
                    where !key.isEmpty && seen.insert(key).inserted && JSObject.arrayIndex(key) == nil
                        && list?.inheritsStoredProperty(key) == false
                    {
                        keys.append(key)
                    }
                }
                return keys
            },
            value: { [weak self, weak list] key in
                guard let self else { return nil }
                if let index = JSObject.arrayIndex(key) {
                    let entries = nodes()
                    return entries.indices.contains(index) ? wrap(entries[index]) : nil
                }
                guard named, list?.inheritsStoredProperty(key) == false else { return nil }
                return Self.namedItem(key, nodes: nodes()).map(wrap)
            }
        )
    }

    /// The caller supplies a frozen list or a query against the current document.
    func makeCollection(named: Bool = true, optionsOf select: Node? = nil, nodes: @escaping () -> [Node])
        -> JSValue
    {
        let type =
            select != nil
            ? collectionInterfaces.optionsCollection
            : (named ? collectionInterfaces.htmlCollection : collectionInterfaces.nodeList)
        let list = context.makeHostObject(prototype: type)
        installCollectionIndices(on: list, named: named, select: select, nodes: nodes)
        if named {
            if select == nil { list.defineAccessor("length") { .number(Double(nodes().count)) } }
            list.defineHostFunction("item") { [weak self] arguments in
                try self?.collectionItem(arguments, nodes: nodes) ?? .null
            }
            list.defineHostFunction("namedItem") { [weak self] arguments in
                guard let self, let name = arguments.first else { throw JSError.type("Missing name") }
                return wrap(Self.namedItem(try context.string(name), nodes: nodes()))
            }
        } else {
            list.hostState = NodeListSource(nodes)
        }
        return .object(list)
    }

    /// Mutation records and selector results expose static NodeLists, unlike the live collections
    /// above that recompute their contents for each access.
    func makeStaticNodeList(_ nodes: [Node]) -> JSValue {
        makeCollection(named: false) { nodes }
    }
}
