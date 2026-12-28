import DOM
import JavaScript

/// An attribute outlives its position in the list. Removal preserves the last
/// value, even when a new attribute with the same name is immediately added.
private final class AttributeView {
    let name: QualifiedName
    weak var owner: Node?
    var detachedValue: DOMString = ""
    weak var detachedDocument: Node?

    init(_ name: QualifiedName, owner: Node?) {
        self.name = name
        self.owner = owner
    }

    var document: Node? { owner?.ownerDocument ?? detachedDocument }
    var value: DOMString { owner?.attributeList[dom: name] ?? detachedValue }

    static func from(_ receiver: JSValue?) throws -> AttributeView {
        guard case .object(let object) = receiver, let attr = object.hostState as? AttributeView else {
            throw JSError.type("Expected an Attr")
        }
        return attr
    }

    static func install(on interface: JSHostInterface, bridge: ScriptBridge) {
        for key in ["name", "nodeName"] {
            interface.getter(key) { .string(try from($0).name.qualified) }
        }
        interface.getter("localName") { .string(try from($0).name.localName) }
        interface.getter("prefix") { try from($0).name.prefix.map(JSValue.string) ?? .null }
        interface.getter("namespaceURI") { try from($0).name.namespace.map(JSValue.string) ?? .null }
        interface.getter("specified") {
            _ = try from($0)
            return .boolean(true)
        }
        interface.getter("nodeType") {
            _ = try from($0)
            return .number(2)
        }
        interface.getter("ownerElement") { [weak bridge] receiver in
            try bridge?.wrap(from(receiver).owner) ?? .null
        }
        interface.accessor(
            "value",
            get: AttributeInterfaces.value,
            set: { [weak bridge] receiver, input in
                guard let bridge else { return }
                let attr = try from(receiver)
                try attr.setValue(rawValue: input, sink: "Attr value", in: bridge)
            }
        )
    }

    func setValue(
        rawValue: JSValue,
        sink: String,
        nullToEmpty: Bool = false,
        undefinedToEmpty: Bool = false,
        in bridge: ScriptBridge
    ) throws {
        if let owner,
            let sinkType = ScriptTrustedTypes.attributeType(
                tagName: owner.tag,
                attribute: name.localName,
                elementNamespace: owner.namespace.uri,
                attributeNamespace: name.namespace
            )
        {
            let enforced = try bridge.trustedTypes.enforceDOMString(
                sinkType,
                sink: sink,
                value: rawValue,
                nullToEmpty: nullToEmpty,
                undefinedToEmpty: undefinedToEmpty
            )
            bridge.changeAttribute(name, on: owner, to: enforced)
            return
        }
        let value: DOMString
        switch rawValue {
        case .null where nullToEmpty: value = ""
        case .undefined where undefinedToEmpty: value = ""
        default: value = try bridge.context.domString(rawValue)
        }
        if let owner {
            bridge.changeAttribute(name, on: owner, to: value)
        } else {
            detachedValue = value
        }
    }
}

/// Observing at the DOM layer catches removals through every reflector, before
/// any script can read an old Attr or reinsert its name.
private final class AttributeMap: DOMMutationObserver {
    weak var element: Node?
    weak var registration: DOMMutationRegistration?
    private(set) var views: [QualifiedName: JSObject] = [:]

    init(_ element: Node) {
        self.element = element
        registration =
            element.observeMutations(
                self,
                options: DOMMutationObserverOptions(attributes: true, attributeOldValue: true)
            ).registration
    }

    func enqueueMutation(_ mutation: DOMMutation) {
        if let name = mutation.attribute, mutation.target.attributeList[name] == nil,
            let value = mutation.oldValue
        {
            detach(name, value: value)
        }
    }

    func registerTransientMutationNode(_ node: Node) {}

    private func detach(_ name: QualifiedName, value: DOMString) {
        guard let attr = views.removeValue(forKey: name)?.hostState as? AttributeView else { return }
        attr.detachedValue = value
        attr.detachedDocument = attr.owner?.ownerDocument
        attr.owner = nil
    }

    static func from(_ receiver: JSValue) throws -> AttributeMap {
        guard case .object(let object) = receiver, let map = object.hostState as? AttributeMap else {
            throw JSError.type("Expected a NamedNodeMap")
        }
        return map
    }

    var entries: [AttributeList.Entry] { element?.attributeList.entries ?? [] }

    func item(_ index: Int, in bridge: ScriptBridge) -> JSObject? {
        guard entries.indices.contains(index) else { return nil }
        return attribute(entries[index], in: bridge)
    }

    func attribute(_ entry: AttributeList.Entry?, in bridge: ScriptBridge) -> JSObject? {
        guard let element, let entry else { return nil }
        let name = entry.name
        if let cached = views[name] { return cached }
        let object = bridge.attributeInterfaces.makeAttribute(name, owner: element, in: bridge)
        views[name] = object
        return object
    }

    func set(_ value: JSValue?, in bridge: ScriptBridge) throws -> JSValue {
        let attr = try AttributeView.from(value)
        guard case .object(let object) = value, let element else { return .null }
        if let owner = attr.owner {
            guard owner === element else {
                throw JSHostException("InUseAttributeError", "Attribute is in use")
            }
            return .object(object)
        }
        let text: DOMString
        if let sinkType = ScriptTrustedTypes.attributeType(
            tagName: element.tag,
            attribute: attr.name.localName,
            elementNamespace: element.namespace.uri,
            attributeNamespace: attr.name.namespace
        ) {
            text = try bridge.trustedTypes.enforceDOMString(
                sinkType,
                sink: "Element setAttributeNode",
                value: .domString(attr.value)
            )
        } else {
            text = attr.value
        }
        let old = element.attributeList.entry(named: attr.name)
        let previous = attribute(old, in: bridge)
        if let old { detach(old.name, value: old.domValue) }
        attr.owner = element
        views[attr.name] = object
        bridge.changeAttribute(attr.name, on: element, to: text)
        return previous.map(JSValue.object) ?? .null
    }

    func remove(_ entry: AttributeList.Entry?, in bridge: ScriptBridge) throws -> JSValue {
        guard let element, let entry, let attr = attribute(entry, in: bridge) else {
            throw JSHostException("NotFoundError", "No such attribute")
        }
        bridge.changeAttribute(entry.name, on: element, to: nil)
        return .object(attr)
    }
}

final class AttributeInterfaces {
    private let attrPrototype: JSObject
    private let mapPrototype: JSObject
    private var collections: [ObjectIdentifier: JSObject] = [:]
    var isEmpty: Bool { collections.isEmpty }

    static func ownerDocument(of receiver: JSValue) throws -> Node? {
        try AttributeView.from(receiver).document
    }

    static func ownerElement(of receiver: JSValue) throws -> Node? {
        try AttributeView.from(receiver).owner
    }

    static func adopt(_ receiver: JSValue, into document: Node, in bridge: ScriptBridge) throws {
        let attr = try AttributeView.from(receiver)
        if let owner = attr.owner {
            bridge.changeAttribute(attr.name, on: owner, to: nil)
            attr.owner = nil
        }
        attr.detachedDocument = document
    }

    static func value(of receiver: JSValue) throws -> JSValue {
        .domString(try AttributeView.from(receiver).value)
    }

    static func setValue(
        rawValue: JSValue,
        sink: String,
        nullToEmpty: Bool = false,
        undefinedToEmpty: Bool = false,
        of receiver: JSValue,
        in bridge: ScriptBridge
    ) throws {
        try AttributeView.from(receiver).setValue(
            rawValue: rawValue,
            sink: sink,
            nullToEmpty: nullToEmpty,
            undefinedToEmpty: undefinedToEmpty,
            in: bridge
        )
    }

    static func matches(_ lhs: JSValue, _ rhs: JSValue, byValue: Bool) throws -> Bool {
        let a = try AttributeView.from(lhs)
        let b = try AttributeView.from(rhs)
        if !byValue { return a === b }
        return a.name.namespace == b.name.namespace
            && a.name.localName.utf8.elementsEqual(b.name.localName.utf8)
            && a.value == b.value
    }

    static func position(of value: JSValue) throws -> DocumentPosition.Target {
        let view = try AttributeView.from(value)
        return .init(attribute: view.name, owner: view.owner, identity: ObjectIdentifier(view))
    }

    static func isAttribute(_ receiver: JSValue) -> Bool {
        guard case .object(let object) = receiver else { return false }
        return object.hostState is AttributeView
    }

    init(_ bridge: ScriptBridge, inheriting node: JSObject) {
        let context = bridge.context
        attrPrototype = context.installHostInterface("Attr", inheriting: node) {
            AttributeView.install(on: $0, bridge: bridge)
        }
        mapPrototype = context.installHostInterface("NamedNodeMap") { interface in
            context.installArrayLikeIterator(on: interface.prototype)
            interface.getter("length") { .number(Double(try AttributeMap.from($0).entries.count)) }
            interface.method("item", length: 1) { [weak bridge] receiver, arguments in
                let map = try AttributeMap.from(receiver)
                guard let bridge, let input = arguments.first else { throw JSError.type("Missing index") }
                let index = Int(try bridge.context.int32(input))
                return map.item(index, in: bridge).map(JSValue.object) ?? .null
            }
            for method in ["getNamedItem", "removeNamedItem", "getNamedItemNS", "removeNamedItemNS"] {
                let ns = method.hasSuffix("NS")
                interface.method(method, length: ns ? 2 : 1) { [weak bridge] receiver, arguments in
                    guard let bridge else { return .undefined }
                    let map = try AttributeMap.from(receiver)
                    let entry = try AttributeArgument(arguments, namespaced: ns, in: bridge).lookup(
                        on: map.element
                    )
                    if method.hasPrefix("remove") { return try map.remove(entry, in: bridge) }
                    return map.attribute(entry, in: bridge).map(JSValue.object) ?? .null
                }
            }
            for name in ["setNamedItem", "setNamedItemNS"] {
                interface.method(name, length: 1) { [weak bridge] receiver, arguments in
                    guard let bridge else { return .undefined }
                    return try AttributeMap.from(receiver).set(arguments.first, in: bridge)
                }
            }
        }
    }

    func visitCachedObjects(for node: Node, alongside owner: JSObject, in graph: inout JSReferenceGraph) {
        guard let object = collections[ObjectIdentifier(node)], let map = object.hostState as? AttributeMap
        else { return }
        graph.visitCached(object, alongside: owner)
        for attribute in map.views.values { graph.visitCached(attribute, alongside: owner) }
    }

    func forget(_ node: Node) {
        guard !collections.isEmpty,
            let map = collections.removeValue(forKey: ObjectIdentifier(node))?.hostState as? AttributeMap,
            let registration = map.registration
        else { return }
        node.removeMutationRegistration(registration)
    }

    func close() {
        for object in collections.values {
            if let map = object.hostState as? AttributeMap, let registration = map.registration {
                map.element?.removeMutationRegistration(registration)
            }
        }
        collections.removeAll()
    }

    func clone(_ receiver: JSValue, into document: Node?, in bridge: ScriptBridge) throws -> JSValue {
        let source = try AttributeView.from(receiver)
        return .object(
            makeAttribute(
                source.name,
                owner: nil,
                in: bridge,
                detachedDocument: document ?? source.document,
                detachedValue: source.value
            )
        )
    }

    fileprivate func makeAttribute(
        _ name: QualifiedName,
        owner: Node?,
        in bridge: ScriptBridge,
        detachedDocument: Node? = nil,
        detachedValue: DOMString = ""
    ) -> JSObject {
        let object = bridge.context.makeHostObject(prototype: attrPrototype)
        let attribute = AttributeView(name, owner: owner)
        attribute.detachedDocument = detachedDocument
        attribute.detachedValue = detachedValue
        object.hostState = attribute
        return object
    }

    private func collection(for element: Node, in bridge: ScriptBridge) -> JSObject {
        let id = ObjectIdentifier(element)
        if let existing = collections[id] { return existing }
        let map = AttributeMap(element)
        let object = bridge.context.makeHostObject(prototype: mapPrototype)
        object.hostState = map
        func index(_ key: String) -> Int? {
            guard let index = UInt32(key), index != .max, String(index) == key else { return nil }
            return Int(index)
        }
        // Indexed properties take precedence. Ordinary prototype members hide names.
        let visible = { [weak bridge, weak mapPrototype] (key: String) -> Bool in
            guard let bridge, let mapPrototype, index(key) == nil else { return false }
            return (try? bridge.context.hasProperty(key, of: .object(mapPrototype))) == false
        }
        object.defineLiveProperties(
            keys: {
                let entries = map.entries
                var seen = Set<String>()
                let names = entries.map { $0.name.qualified }.filter {
                    (map.element?.usesHTMLCasing != true || $0 == $0.asciiLowercased)
                        && seen.insert($0).inserted && visible($0)
                }
                return entries.indices.map(String.init) + names
            },
            value: { [weak bridge] key in
                guard let bridge else { return nil }
                if let index = index(key) { return map.item(index, in: bridge).map(JSValue.object) }
                guard visible(key) else { return nil }
                guard map.element?.usesHTMLCasing != true || key == key.asciiLowercased else { return nil }
                return map.attribute(map.element?.attribute(qualified: key), in: bridge).map(JSValue.object)
            }
        )
        collections[id] = object
        return object
    }

    func install(onDocument interface: JSHostInterface, in bridge: ScriptBridge) {
        for method in ["createAttribute", "createAttributeNS"] {
            let ns = method.hasSuffix("NS")
            interface.method(method, length: ns ? 2 : 1) { [weak bridge] receiver, arguments in
                guard let bridge else { return .undefined }
                let document = try bridge.wrappedParent(receiver, as: .document)
                let name = try AttributeArgument(arguments, namespaced: ns, in: bridge).validated(
                    html: document.isHTMLDocument
                )
                return .object(
                    bridge.attributeInterfaces.makeAttribute(
                        name,
                        owner: nil,
                        in: bridge,
                        detachedDocument: document
                    )
                )
            }
        }
    }

    func install(onElement element: JSHostInterface, in bridge: ScriptBridge) {
        element.getter("attributes") { [weak bridge, weak self] receiver in
            guard let bridge, let self else { return .undefined }
            return .object(try collection(for: bridge.wrappedElement(from: receiver), in: bridge))
        }
        element.method("hasAttributes", length: 0) { [weak bridge] receiver, _ in
            guard let bridge else { return .undefined }
            return .boolean(try !bridge.wrappedElement(from: receiver).attributeList.entries.isEmpty)
        }
        element.method("getAttributeNames", length: 0) { [weak bridge] receiver, _ in
            guard let bridge else { return .undefined }
            let names = try bridge.wrappedElement(from: receiver).attributeList.names
            return try bridge.context.makeArray(names.map(JSValue.string))
        }
        for method in [
            "getAttribute", "hasAttribute", "removeAttribute", "getAttributeNode",
            "getAttributeNS", "hasAttributeNS", "removeAttributeNS", "getAttributeNodeNS",
        ] {
            let ns = method.hasSuffix("NS")
            element.method(method, length: ns ? 2 : 1) { [weak bridge, weak self] receiver, arguments in
                guard let bridge, let self else { return .undefined }
                let node = try bridge.wrappedElement(from: receiver)
                let entry = try AttributeArgument(arguments, namespaced: ns, in: bridge).lookup(on: node)
                switch method {
                case "getAttribute", "getAttributeNS": return entry.map { .domString($0.domValue) } ?? .null
                case "hasAttribute", "hasAttributeNS": return .boolean(entry != nil)
                case "removeAttribute", "removeAttributeNS":
                    if let entry {
                        bridge.changeAttribute(entry.name, on: node, to: nil)
                    }
                    return .undefined
                default:
                    let map = try AttributeMap.from(.object(collection(for: node, in: bridge)))
                    return map.attribute(entry, in: bridge).map(JSValue.object) ?? .null
                }
            }
        }
        element.method("toggleAttribute", length: 1) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let node = try bridge.wrappedElement(from: receiver)
            let input = try AttributeArgument(arguments, namespaced: false, in: bridge)
            let name = try input.validated(html: node.usesHTMLCasing)
            let existing = input.lookup(on: node)
            let present: Bool
            switch arguments.dropFirst().first {
            case nil, .undefined: present = existing == nil
            case let force?: present = force.isTruthy
            }
            if let existing, !present {
                bridge.changeAttribute(existing.name, on: node, to: nil)
            } else if existing == nil, present {
                bridge.changeAttribute(name, on: node, to: "")
            }
            return .boolean(present)
        }
        let bridgeRef = bridge.selfRef
        element.method("setAttribute", length: 2) { receiver, arguments in
            try bridgeRef.withBridge { bridge in
                let node = try bridge.wrappedElement(from: receiver)
                guard arguments.count >= 2 else { throw JSError.type("Missing attribute argument") }
                let rawName: String
                if case .string(let s) = arguments[0], s.isWellFormed {
                    rawName = s.text
                } else {
                    rawName = try bridge.context.string(arguments[0])
                }
                let rawValue = arguments[1]
                let isTrusted: Bool
                if case .object = rawValue {
                    isTrusted = bridge.trustedTypes.isTrustedObject(rawValue)
                } else {
                    isTrusted = false
                }
                let convertedRaw: DOMString?
                if isTrusted {
                    convertedRaw = nil
                } else if case .string(let s) = rawValue, s.isWellFormed {
                    convertedRaw = .unicode(s.text)
                } else {
                    convertedRaw = try bridge.context.domString(rawValue)
                }
                guard Node.isValidAttributeName(rawName) else {
                    throw JSHostException("InvalidCharacterError", "Invalid attribute name")
                }
                let localName = node.usesHTMLCasing ? rawName.asciiLowercased : rawName
                let name = QualifiedName(localName)
                let sinkType = ScriptTrustedTypes.attributeType(
                    tagName: node.tag,
                    attribute: localName,
                    elementNamespace: node.namespace.uri,
                    attributeNamespace: nil
                )
                let value: DOMString
                if let sinkType {
                    value = try bridge.trustedTypes.enforceDOMString(
                        sinkType,
                        sink: "Element setAttribute",
                        value: isTrusted ? rawValue : .domString(convertedRaw!)
                    )
                } else {
                    value = try convertedRaw ?? bridge.context.domString(rawValue)
                }
                // Setting a value retains the prefix of an existing attribute.
                let target: QualifiedName
                if node.attributeList.entries.isEmpty {
                    target = name
                } else {
                    target = node.attributeList.first(qualified: localName)?.name ?? name
                }
                bridge.changeAttribute(target, on: node, to: value)
                return .undefined
            } ?? .undefined
        }
        element.method("setAttributeNS", length: 3) { receiver, arguments in
            try bridgeRef.withBridge { bridge in
                let node = try bridge.wrappedElement(from: receiver)
                guard arguments.count >= 3 else { throw JSError.type("Missing attribute argument") }
                let input = try AttributeArgument(arguments, namespaced: true, in: bridge)
                let rawValue = arguments[2]
                let isTrusted: Bool
                if case .object = rawValue {
                    isTrusted = bridge.trustedTypes.isTrustedObject(rawValue)
                } else {
                    isTrusted = false
                }
                let convertedRaw: DOMString? = isTrusted ? nil : try bridge.context.domString(rawValue)
                let name = try input.validated(html: node.usesHTMLCasing)
                let sinkType = ScriptTrustedTypes.attributeType(
                    tagName: node.tag,
                    attribute: name.localName,
                    elementNamespace: node.namespace.uri,
                    attributeNamespace: name.namespace
                )
                let value: DOMString
                if let sinkType {
                    value = try bridge.trustedTypes.enforceDOMString(
                        sinkType,
                        sink: "Element setAttributeNS",
                        value: isTrusted ? rawValue : .domString(convertedRaw!)
                    )
                } else {
                    value = try convertedRaw ?? bridge.context.domString(rawValue)
                }
                // Setting a value retains the prefix of an existing attribute.
                let target = node.attributeList.entry(named: name)?.name ?? name
                bridge.changeAttribute(target, on: node, to: value)
                return .undefined
            } ?? .undefined
        }
        for method in ["setAttributeNode", "setAttributeNodeNS", "removeAttributeNode"] {
            element.method(method, length: 1) { [weak bridge, weak self] receiver, arguments in
                guard let bridge, let self else { return .undefined }
                let node = try bridge.wrappedElement(from: receiver)
                let map = try AttributeMap.from(.object(collection(for: node, in: bridge)))
                if method != "removeAttributeNode" { return try map.set(arguments.first, in: bridge) }
                let attr = try AttributeView.from(arguments.first)
                guard attr.owner === node else { throw JSHostException("NotFoundError", "No such attribute") }
                return try map.remove(node.attributeList.entry(named: attr.name), in: bridge)
            }
        }
    }
}

/// Web IDL converts all arguments, including a setter's value, before DOM
/// name validation. Lookup by local name does not validate or lowercase it.
private struct AttributeArgument {
    let namespace: String?
    let name: String
    let namespaced: Bool

    init(_ arguments: [JSValue], namespaced: Bool, in bridge: ScriptBridge) throws {
        self.namespaced = namespaced
        guard arguments.count >= (namespaced ? 2 : 1) else { throw JSError.type("Missing attribute name") }
        if namespaced {
            switch arguments[0] {
            case .null, .undefined: namespace = nil
            default: namespace = try bridge.context.string(arguments[0])
            }
        } else {
            namespace = nil
        }
        name = try bridge.context.string(arguments[namespaced ? 1 : 0])
    }

    func lookup(on node: Node?) -> AttributeList.Entry? {
        if namespaced {
            return node?.attributeList.entry(named: QualifiedName(name, namespace: namespace))
        }
        return node?.attribute(qualified: name)
    }

    func validated(html: Bool) throws -> QualifiedName {
        if namespaced {
            do {
                return try Node.validatedName(name, namespace: namespace, attribute: true)
            } catch {
                throw JSHostException(error.rawValue, "Invalid attribute name or namespace")
            }
        }
        guard Node.isValidAttributeName(name) else {
            throw JSHostException("InvalidCharacterError", "Invalid attribute name")
        }
        return QualifiedName(html ? name.asciiLowercased : name)
    }
}

extension ScriptBridge {
    /// `settle` completes state that belongs to the new value before custom
    /// element reactions can observe it.
    func changeAttribute(
        _ name: QualifiedName,
        on node: Node,
        to value: DOMString?,
        settle: () -> Void = {}
    ) {
        let (changed, previous) = node.updateAttributeReturningOld(name, value: value)
        guard changed else { return }
        settle()
        if name.namespace == nil {
            attributeDidChange(name.localName, on: node, updatesFormOwners: false)
        } else {
            needsLayout = true
        }
        if hasCustomElementDefinitions {
            customElements.attributeChanged(name, on: node, from: previous, to: value)
            if name.namespace == nil { customElements.updateFormOwners(afterChanging: name.localName) }
        }
    }
}
