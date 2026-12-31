import CSS
import DOM
import JavaScript

enum CollectionKind {
    case html
    case options(Node)
    case formControls, nodeList, radioGroup

    var named: Bool {
        switch self {
        case .html, .options, .formControls: true
        case .nodeList, .radioGroup: false
        }
    }
}

/// An iteration reads length and each index in turn. Walk the subtree once
/// per document revision. Weak entries let removed elements die even when
/// the script keeps the list without reading it again.
final class LiveElementIndex {
    struct Entry {
        weak var node: Node?
    }

    private let root: Node
    private weak var document: Node?
    private var revision: UInt64 = 0
    private var entries: [Entry] = []

    init(_ root: Node) {
        self.root = root
    }

    // A detached root can move between documents and back without changing
    // the original document's revision. Query it directly until reconnected.
    func matches(_ nodes: () -> [Node]) -> [Entry]? {
        guard root.isConnected, let owner = root.nodeDocument else { return nil }
        if document !== owner || revision != owner.selectorRevision {
            entries = nodes().map { Entry(node: $0) }
            document = owner
            revision = owner.selectorRevision
        }
        return entries
    }
}

final class CollectionSource: JSReferenceHolder {
    let kind: CollectionKind
    let index: LiveElementIndex?
    let nodes: () -> [Node]
    weak var snapshotBridge: ScriptBridge?

    func visitReferences(_ graph: inout JSReferenceGraph) {
        guard let snapshotBridge else { return }
        for node in nodes() {
            if let wrapper = snapshotBridge.cachedWrapper(for: node) { graph.link(self, to: wrapper) }
        }
    }

    init(_ kind: CollectionKind, queryRoot: Node?, _ nodes: @escaping () -> [Node]) {
        self.index = queryRoot.map(LiveElementIndex.init)
        self.kind = kind
        self.nodes = nodes
    }

    static func from(_ receiver: JSValue) throws -> CollectionSource {
        guard case .object(let object) = receiver, let source = object.hostState as? CollectionSource else {
            throw JSError.type("Expected a collection")
        }
        return source
    }

    static func from(_ receiver: JSValue, named: Bool) throws -> CollectionSource {
        let source = try from(receiver)
        guard source.kind.named == named else {
            throw JSError.type(named ? "Expected an HTMLCollection" : "Expected a NodeList")
        }
        return source
    }

    static func radioGroup(_ receiver: JSValue) throws -> CollectionSource {
        let source = try from(receiver)
        guard case .radioGroup = source.kind else { throw JSError.type("Expected a RadioNodeList") }
        return source
    }
}

struct CollectionInterfaces {
    let nodeList: JSObject
    let htmlCollection: JSObject
    let optionsCollection: JSObject
    let radioNodeList: JSObject
    let formControlsCollection: JSObject

    init(_ bridge: ScriptBridge) {
        let context = bridge.context
        func installList(_ interface: JSHostInterface, named: Bool) {
            interface.getter("length") { receiver in
                let source = try CollectionSource.from(receiver, named: named)
                let count = source.index?.matches(source.nodes)?.count ?? source.nodes().count
                return .number(Double(count))
            }
            interface.method("item", length: 1) { [weak bridge] receiver, arguments in
                let source = try CollectionSource.from(receiver, named: named)
                return try bridge?.collectionItem(arguments, cache: source.index, nodes: source.nodes)
                    ?? .null
            }
        }

        nodeList = context.installHostInterface("NodeList") { interface in
            installList(interface, named: false)
            context.installValueIterable(on: interface.prototype)
        }
        htmlCollection = context.installHostInterface("HTMLCollection") { interface in
            installList(interface, named: true)
            interface.method("namedItem", length: 1) { [weak bridge] receiver, arguments in
                let source = try CollectionSource.from(receiver, named: true)
                guard let bridge, let name = arguments.first else { throw JSError.type("Missing name") }
                return try bridge.wrap(
                    ScriptBridge.namedItem(bridge.context.string(name), nodes: source.nodes())
                )
            }
        }
        context.installArrayLikeIterator(on: htmlCollection)
        radioNodeList = context.installHostInterface("RadioNodeList", inheriting: nodeList) { interface in
            interface.accessor(
                "value",
                get: { receiver in
                    let nodes = try CollectionSource.radioGroup(receiver).nodes()
                    guard let radio = nodes.first(where: { $0.checkableType == .radio && $0.inputChecked })
                    else { return .string("") }
                    return .domString(radio.domControlValue)
                },
                set: { [weak bridge] receiver, value in
                    guard let bridge else { return }
                    let source = try CollectionSource.radioGroup(receiver)
                    let value = try bridge.context.domString(value)
                    let radio = source.nodes().first {
                        $0.checkableType == .radio && $0.domControlValue == value
                    }
                    radio?.inputChecked = true
                }
            )
        }
        formControlsCollection = context.installHostInterface(
            "HTMLFormControlsCollection",
            inheriting: htmlCollection
        ) { interface in
            interface.method("namedItem", length: 1) { [weak bridge] receiver, arguments in
                let source = try CollectionSource.from(receiver)
                guard let bridge, case .formControls = source.kind, let name = arguments.first else {
                    throw JSError.type("Expected an HTMLFormControlsCollection and a name")
                }
                return try bridge.namedControl(bridge.context.string(name), nodes: source.nodes) ?? .null
            }
        }
        let options = WebInterface.webHTMLOptionsCollection
        optionsCollection = context.installHostInterface(options.rawValue, inheriting: htmlCollection) {
            bridge.installSelectionMembers(on: $0, kind: options)
        }
    }
}

extension ScriptBridge {
    func installParentSelectors(on prototype: JSHostInterface, for kind: ParentNodeKind) {
        let bridgeRef = selfRef
        prototype.method("querySelector", length: 1) { receiver, arguments in
            try bridgeRef.withBridge { bridge in
                let scope = try bridge.wrappedParent(receiver, as: kind)
                let selector = try bridge.selector(from: arguments)
                return bridge.wrapNode(scope.firstElementDescendant { selector.matches($0, scope: scope) })
            } ?? .undefined
        }
        prototype.method("querySelectorAll", length: 1) { receiver, arguments in
            try bridgeRef.withBridge { bridge in
                let scope = try bridge.wrappedParent(receiver, as: kind)
                let selector = try bridge.selector(from: arguments)
                return bridge.makeStaticNodeList(
                    scope.matchingElementDescendants { selector.matches($0, scope: scope) }
                )
            } ?? .undefined
        }
        if kind != .fragment { installCollectionMethods(on: prototype, for: kind) }
        guard kind != .element else { return }
        prototype.method("getElementById", length: 1) { receiver, arguments in
            try bridgeRef.withBridge { bridge in
                let scope = try bridge.wrappedParent(receiver, as: kind)
                guard let value = arguments.first else { throw JSError.type("Missing element ID") }
                if case .string(let s) = value, s.isWellFormed {
                    return bridge.wrapNode(scope.elementByID(.unicode(s.text)))
                }
                return bridge.wrapNode(try scope.elementByID(bridge.context.domString(value)))
            } ?? .undefined
        }
        guard kind == .document else { return }
        prototype.method("getElementsByName", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let document = try wrappedParent(receiver, as: .document)
            guard let value = arguments.first else { throw JSError.type("Missing element name") }
            let name = try context.domString(value)
            let attribute = QualifiedName("name")
            return makeCollection(.nodeList, owner: cachedWrapper(for: document), queryRoot: document) {
                document.matchingElementDescendants {
                    $0.namespace == .html && $0.attributeList[dom: attribute] == name
                }
            }
        }
    }

    func installElementCollections(on object: JSObject, scope: Node, for kind: WebInterface) {
        if kind == .webHTMLSelectElement {
            installCollectionIndices(on: object, select: scope, nodes: { scope.options })
        } else if kind == .webHTMLFormElement {
            installCollectionIndices(on: object, nodes: { scope.formControls })
        }
    }

    private func installCollectionMethods(on prototype: JSHostInterface, for kind: ParentNodeKind) {
        prototype.method("getElementsByTagName", length: 1) {
            [weak self] receiver, arguments in
            guard let self else { return .null }
            let scope = try wrappedParent(receiver, as: kind)
            guard let name = arguments.first?.description else { throw JSError.type("Missing tag name") }
            let htmlName = name.asciiLowercased
            return makeCollection(owner: cachedWrapper(for: scope), queryRoot: scope) {
                scope.matchingElementDescendants {
                    name == "*" || $0.qualifiedName == ($0.usesHTMLCasing ? htmlName : name)
                }
            }
        }
        prototype.method("getElementsByTagNameNS", length: 2) {
            [weak self] receiver, arguments in
            guard let self else { return .null }
            let scope = try wrappedParent(receiver, as: kind)
            guard arguments.count >= 2 else { throw JSError.type("Missing namespace or local name") }
            let requestedNamespace: String?
            switch arguments[0] {
            case .null, .undefined: requestedNamespace = nil
            default:
                let value = try context.string(arguments[0])
                requestedNamespace = value.isEmpty ? nil : value
            }
            let localName = try context.string(arguments[1])
            return makeCollection(owner: cachedWrapper(for: scope), queryRoot: scope) {
                scope.matchingElementDescendants { node in
                    let nsMatches = requestedNamespace == "*" || node.namespace.uri == requestedNamespace
                    let nameMatches = localName == "*" || node.tag == localName
                    return nsMatches && nameMatches
                }
            }
        }
        prototype.method("getElementsByClassName", length: 1) {
            [weak self] receiver, arguments in
            guard let self else { return .null }
            let scope = try wrappedParent(receiver, as: kind)
            guard let source = arguments.first?.description else { throw JSError.type("Missing class names") }
            let requested = classTokens(source)
            return makeCollection(owner: cachedWrapper(for: scope), queryRoot: scope) {
                guard !requested.isEmpty else { return [] }
                return scope.matchingElementDescendants { node in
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
        window.defineThrowingAccessor(
            "name",
            getter: { [weak self] in .string(self?.windowDocument.window.name ?? "") },
            setter: { [weak self] value in
                guard let self else { return }
                windowDocument.window.name = try context.string(value)
            }
        )
        window.defineAccessor("length") { [weak self] in .number(Double(self?.frameElements.count ?? 0)) }
        context.installGlobalNames(
            keys: { [weak self] in self?.documentNames.keys.sorted() ?? [] },
            value: { [weak self] name in
                guard let self else { return nil }
                if let index = JSObject.arrayIndex(name) {
                    let frames = frameElements
                    if frames.indices.contains(index), let identity = self.frames?.window(of: frames[index]) {
                        return try? proxy(for: identity)
                    }
                }
                guard let matches = documentNames[name], let first = matches.first else {
                    return nil
                }
                if let child = matches.first(where: {
                    ($0.tag == "iframe" || $0.tag == "frame") && $0["name"] == name
                }),
                    let identity = frames?.window(of: child)
                {
                    return try? proxy(for: identity)
                }
                if matches.count == 1 { return wrap(first) }
                return makeCollection { [weak self] in self?.documentNames[name] ?? [] }
            }
        )
    }

    private var frameElements: [Node] {
        var result: [Node] = []
        document.forEachElementDescendant { node in
            if node.namespace == .html,
                node.tag == "iframe" || node.tag == "frame" || node.objectRepresentation == .document
            {
                result.append(node)
            }
        }
        return result
    }

    private var documentNames: [String: [Node]] {
        let revision = document.namedAccessRevision
        if let cachedNames, cachedNames.revision == revision { return cachedNames.names }
        var names: [String: [Node]] = [:]
        document.forEachElementDescendant { node in
            guard node.namespace == .html, !node.attributeList.entries.isEmpty else { return }
            let id = node["id"]
            if let id, !id.isEmpty { names[id, default: []].append(node) }
            if node.isWindowNamedTag,
                let name = node["name"], !name.isEmpty, name != id
            {
                names[name, default: []].append(node)
            }
        }
        cachedNames = (revision, names)
        return names
    }

    func collectionItem(_ arguments: [JSValue], cache: LiveElementIndex? = nil, nodes: () -> [Node]) throws
        -> JSValue
    {
        guard let value = arguments.first else { throw JSError.type("Missing index") }
        let index = Int(try context.int32(value))
        return wrap(Self.collectionNode(at: index, cache: cache, nodes: nodes))
    }

    private static func collectionNode(at position: Int, cache: LiveElementIndex?, nodes: () -> [Node])
        -> Node?
    {
        if let entries = cache?.matches(nodes) {
            return entries.indices.contains(position) ? entries[position].node : nil
        }
        let entries = nodes()
        return entries.indices.contains(position) ? entries[position] : nil
    }

    static func namedItem(_ key: String, nodes: [Node]) -> Node? {
        guard !key.isEmpty else { return nil }
        return nodes.first { matchesName($0, key) }
    }

    private func installCollectionIndices(
        on list: JSObject,
        kind: CollectionKind = .nodeList,
        select: Node? = nil,
        cache: LiveElementIndex? = nil,
        nodes: @escaping () -> [Node]
    ) {
        list.defineLiveProperties(
            indexed: true,
            setIndex: select.map { owner in
                { [weak self] index, value in
                    try self?.setOption(value, at: index, on: owner)
                }
            },
            keys: { [weak list] in
                let elements = nodes()
                var keys = elements.indices.map(String.init)
                guard kind.named else { return keys }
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
                    return Self.collectionNode(at: index, cache: cache, nodes: nodes).map(wrap)
                }
                guard kind.named, list?.inheritsStoredProperty(key) == false else { return nil }
                if case .formControls = kind { return namedControl(key, nodes: nodes) }
                return Self.namedItem(key, nodes: nodes()).map(wrap)
            }
        )
    }

    private static func matchesName(_ node: Node, _ key: String) -> Bool {
        node["id"]?.utf8.elementsEqual(key.utf8) == true
            || (node.namespace == .html && node["name"]?.utf8.elementsEqual(key.utf8) == true)
    }

    fileprivate func namedControl(_ key: String, nodes: @escaping () -> [Node]) -> JSValue? {
        guard !key.isEmpty else { return nil }
        let matches = { nodes().filter { Self.matchesName($0, key) } }
        let entries = matches()
        guard let first = entries.first else { return nil }
        return entries.count == 1 ? wrap(first) : makeCollection(.radioGroup, nodes: matches)
    }

    /// The caller supplies a frozen list or a query against the current document.
    func makeCollection(
        _ kind: CollectionKind = .html,
        owner: JSObject? = nil,
        snapshot: Bool = false,
        queryRoot: Node? = nil,
        nodes: @escaping () -> [Node]
    ) -> JSValue {
        let type: JSObject
        var select: Node?
        switch kind {
        case .html: type = collectionInterfaces.htmlCollection
        case .nodeList: type = collectionInterfaces.nodeList
        case .formControls: type = collectionInterfaces.formControlsCollection
        case .radioGroup: type = collectionInterfaces.radioNodeList
        case .options(let owner):
            type = collectionInterfaces.optionsCollection
            select = owner
        }
        let list = context.makeHostObject(prototype: type)
        let source = CollectionSource(kind, queryRoot: queryRoot, nodes)
        installCollectionIndices(on: list, kind: kind, select: select, cache: source.index, nodes: nodes)
        if snapshot { source.snapshotBridge = self }
        if let owner { JSHostSlot("owner")[list] = .object(owner) }
        list.hostState = source
        return .object(list)
    }

    /// Mutation records and selector results expose static NodeLists, unlike the live collections
    /// above that recompute their contents for each access.
    func makeStaticNodeList(_ nodes: [Node]) -> JSValue {
        makeCollection(.nodeList, snapshot: true) { nodes }
    }
}
