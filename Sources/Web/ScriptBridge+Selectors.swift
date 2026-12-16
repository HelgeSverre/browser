import CSS
import DOM
import JavaScript

extension ScriptBridge {
    func installSelectors(on object: JSObject, scope: Node) {
        object.defineHostFunction("querySelector") { [weak self, weak scope] arguments in
            guard let self, let scope else { return .null }
            let selector = try selector(from: arguments)
            return scope.descendants.first { selector.matches($0, scope: scope) }.map(wrap) ?? .null
        }
        object.defineHostFunction("querySelectorAll") { [weak self, weak scope] arguments in
            guard let self, let scope else { return .object(JSObject()) }
            let selector = try selector(from: arguments)
            let nodes = scope.descendants.filter { selector.matches($0, scope: scope) }
            return makeCollection(named: false) { nodes }
        }
        object.defineHostFunction("getElementsByTagName") { [weak self, weak scope] arguments in
            guard let self, let scope else { return .null }
            guard let name = arguments.first?.description else { throw JSError.type("Missing tag name") }
            let htmlName = name.lowercased()
            return makeCollection {
                scope.descendants.filter {
                    !$0.tag.hasPrefix("#")
                        && (name == "*" || $0.tag == ($0.namespace == .html ? htmlName : name))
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
        guard let source = arguments.first?.description else { throw JSError.type("Missing selector") }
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

    /// NodeList snapshots and live HTMLCollections share indexed access. The
    /// caller supplies a frozen list or a query against the current document.
    func makeCollection(named: Bool = true, nodes: @escaping () -> [Node]) -> JSValue {
        func namedItem(_ key: String) -> Node? {
            guard named, !key.isEmpty else { return nil }
            return nodes().first { $0["id"] == key || ($0.namespace == .html && $0["name"] == key) }
        }

        let list = JSObject()
        list.defineAccessor("length") { .number(Double(nodes().count)) }
        context.installArrayLikeIterator(on: list)
        list.defineLiveProperties(
            keys: {
                let elements = nodes()
                var keys = elements.indices.map(String.init)
                guard named else { return keys }
                var seen = Set(keys)
                for node in elements {
                    for key in [node["id"], node.namespace == .html ? node["name"] : nil].compactMap({ $0 })
                    where !key.isEmpty && seen.insert(key).inserted {
                        keys.append(key)
                    }
                }
                return keys
            },
            value: { [weak self] key in
                guard let self else { return nil }
                if let index = Int(key), index >= 0, String(index) == key, index < Int(UInt32.max) {
                    let entries = nodes()
                    return entries.indices.contains(index) ? wrap(entries[index]) : nil
                }
                return namedItem(key).map(wrap)
            }
        )
        list.defineHostFunction("item") { [weak self] arguments in
            guard let value = arguments.first else { throw JSError.type("Missing index") }
            guard let self else { return .null }
            let index = Int(try context.int32(value))
            let entries = nodes()
            guard entries.indices.contains(index) else { return .null }
            return wrap(entries[index])
        }
        if named {
            list.defineHostFunction("namedItem") { [weak self] arguments in
                guard let name = arguments.first?.description else { throw JSError.type("Missing name") }
                return self?.wrap(namedItem(name)) ?? .null
            }
        }
        return .object(list)
    }

    /// Mutation records expose static NodeLists, unlike the query collections
    /// above that recompute their contents for each access.
    func makeStaticNodeList(_ nodes: [Node]) -> JSValue {
        makeCollection(named: false) { nodes }
    }
}
