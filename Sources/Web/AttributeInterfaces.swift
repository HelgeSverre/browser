import DOM
import JavaScript

/// An attribute outlives its position in the list. Removal preserves the last
/// value, even when a new attribute with the same name is immediately added.
private final class AttributeView {
    let name: String
    weak var owner: Node?
    var detachedValue = ""
    weak var detachedDocument: Node?

    init(_ name: String, owner: Node?) {
        self.name = name
        self.owner = owner
    }

    var document: Node? { owner?.ownerDocument ?? detachedDocument }
    var value: String { owner?.attributeList[name] ?? detachedValue }

    static func from(_ receiver: JSValue?) throws -> AttributeView {
        guard case .object(let object) = receiver, let attr = object.hostState as? AttributeView else {
            throw JSError.type("Expected an Attr")
        }
        return attr
    }

    static func install(on interface: JSHostInterface, bridge: ScriptBridge) {
        for key in ["name", "localName", "nodeName"] {
            interface.getter(key) { .string(try from($0).name) }
        }
        for key in ["prefix", "namespaceURI", "parentNode"] {
            interface.getter(key) {
                _ = try from($0)
                return .null
            }
        }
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
        interface.getter("ownerDocument") { [weak bridge] receiver in
            let attribute = try from(receiver)
            guard let bridge else { return .null }
            return bridge.wrap(attribute.document)
        }
        for key in ["value", "nodeValue", "textContent"] {
            interface.accessor(
                key,
                get: { .string(try from($0).value) },
                set: { [weak bridge] receiver, input in
                    guard let bridge else { return }
                    let attr = try from(receiver)
                    let text: String
                    if key != "value", case .null = input {
                        text = ""
                    } else {
                        text = try bridge.context.string(input)
                    }
                    if let owner = attr.owner {
                        owner.setAttribute(attr.name, value: text)
                        bridge.attributeDidChange(attr.name, on: owner)
                    } else {
                        attr.detachedValue = text
                    }
                }
            )
        }
    }
}

/// Observing at the DOM layer catches removals through every reflector, before
/// any script can read an old Attr or reinsert its name.
private final class AttributeMap: DOMMutationObserver {
    weak var element: Node?
    weak var registration: DOMMutationRegistration?
    private var views: [String: JSObject] = [:]

    init(_ element: Node) {
        self.element = element
        registration =
            element.observeMutations(
                self,
                options: DOMMutationObserverOptions(attributes: true, attributeOldValue: true)
            ).registration
    }

    func enqueueMutation(_ mutation: DOMMutation) {
        if let name = mutation.attributeName, mutation.target.attributeList[name] == nil,
            let value = mutation.oldValue
        {
            detach(name, value: value)
        }
    }

    func registerTransientMutationNode(_ node: Node) {}

    private func detach(_ name: String, value: String) {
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

    var names: [String] { element?.attributeList.names ?? [] }

    func item(_ index: Int, in bridge: ScriptBridge) -> JSObject? {
        guard names.indices.contains(index) else { return nil }
        return attribute(names[index], in: bridge)
    }

    func attribute(_ name: String, in bridge: ScriptBridge) -> JSObject? {
        guard let element, element.attributeList[name] != nil else { return nil }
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
        let previous = attribute(attr.name, in: bridge)
        if let old = element.attributeList[attr.name] { detach(attr.name, value: old) }
        element.setAttribute(attr.name, value: attr.value)
        attr.owner = element
        views[attr.name] = object
        bridge.attributeDidChange(attr.name, on: element)
        return previous.map(JSValue.object) ?? .null
    }

    func remove(_ name: String, in bridge: ScriptBridge) throws -> JSValue {
        guard let element, let attr = attribute(name, in: bridge), element.removeAttribute(name) else {
            throw JSHostException("NotFoundError", "No such attribute")
        }
        bridge.attributeDidChange(name, on: element)
        return .object(attr)
    }
}

final class AttributeInterfaces {
    private let attrPrototype: JSObject
    private let mapPrototype: JSObject
    private var collections: [ObjectIdentifier: JSObject] = [:]

    static func ownerDocument(of receiver: JSValue) throws -> Node? {
        try AttributeView.from(receiver).document
    }

    static func matches(_ lhs: JSValue, _ rhs: JSValue, byValue: Bool) throws -> Bool {
        let a = try AttributeView.from(lhs)
        let b = try AttributeView.from(rhs)
        if !byValue { return a === b }
        return a.name.utf8.elementsEqual(b.name.utf8) && a.value.utf8.elementsEqual(b.value.utf8)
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
            interface.getter("length") { .number(Double(try AttributeMap.from($0).names.count)) }
            interface.method("item", length: 1) { [weak bridge] receiver, arguments in
                let map = try AttributeMap.from(receiver)
                guard let bridge, let input = arguments.first else { throw JSError.type("Missing index") }
                let index = Int(try bridge.context.int32(input))
                return map.item(index, in: bridge).map(JSValue.object) ?? .null
            }
            for name in ["getNamedItem", "removeNamedItem", "setNamedItem"] {
                interface.method(name, length: 1) { [weak bridge] receiver, arguments in
                    guard let bridge else { return .undefined }
                    let map = try AttributeMap.from(receiver)
                    if name == "setNamedItem" { return try map.set(arguments.first, in: bridge) }
                    let key = try bridge.attributeName(from: arguments).asciiLowercased
                    if name == "removeNamedItem" { return try map.remove(key, in: bridge) }
                    return map.attribute(key, in: bridge).map(JSValue.object) ?? .null
                }
            }
        }
    }

    func close() {
        for object in collections.values {
            if let map = object.hostState as? AttributeMap, let registration = map.registration {
                map.element?.removeMutationRegistration(registration)
            }
        }
        collections.removeAll()
    }

    func clone(_ receiver: JSValue, in bridge: ScriptBridge) throws -> JSValue {
        let source = try AttributeView.from(receiver)
        return .object(
            makeAttribute(
                source.name,
                owner: nil,
                in: bridge,
                detachedDocument: source.document,
                detachedValue: source.value
            )
        )
    }

    fileprivate func makeAttribute(
        _ name: String,
        owner: Node?,
        in bridge: ScriptBridge,
        detachedDocument: Node? = nil,
        detachedValue: String = ""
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
                let names = map.names
                return names.indices.map(String.init) + names.filter(visible)
            },
            value: { [weak bridge] key in
                guard let bridge else { return nil }
                if let index = index(key) { return map.item(index, in: bridge).map(JSValue.object) }
                guard visible(key) else { return nil }
                return map.attribute(key, in: bridge).map(JSValue.object)
            }
        )
        collections[id] = object
        return object
    }

    func install(onDocument interface: JSHostInterface, in bridge: ScriptBridge) {
        interface.method("createAttribute", length: 1) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let document = try bridge.wrappedParent(receiver, as: .document)
            let name = try bridge.attributeName(from: arguments)
            guard Node.isValidAttributeName(name) else {
                throw JSHostException("InvalidCharacterError", "Invalid attribute name")
            }
            return .object(
                bridge.attributeInterfaces.makeAttribute(
                    name.asciiLowercased,
                    owner: nil,
                    in: bridge,
                    detachedDocument: document
                )
            )
        }
    }

    func install(onElement element: JSHostInterface, in bridge: ScriptBridge) {
        element.getter("attributes") { [weak bridge, weak self] receiver in
            guard let bridge, let self else { return .undefined }
            return .object(try collection(for: bridge.wrappedElement(from: receiver), in: bridge))
        }
        element.method("hasAttributes", length: 0) { [weak bridge] receiver, _ in
            guard let bridge else { return .undefined }
            return .boolean(try !bridge.wrappedElement(from: receiver).attributeList.names.isEmpty)
        }
        element.method("getAttributeNames", length: 0) { [weak bridge] receiver, _ in
            guard let bridge else { return .undefined }
            let names = try bridge.wrappedElement(from: receiver).attributeList.names
            return try bridge.context.makeArray(names.map(JSValue.string))
        }
        for method in ["getAttributeNode", "setAttributeNode", "removeAttributeNode"] {
            element.method(method, length: 1) { [weak bridge, weak self] receiver, arguments in
                guard let bridge, let self else { return .undefined }
                let node = try bridge.wrappedElement(from: receiver)
                let map = try AttributeMap.from(.object(collection(for: node, in: bridge)))
                switch method {
                case "getAttributeNode":
                    let key = try bridge.attributeName(from: arguments).asciiLowercased
                    return map.attribute(key, in: bridge).map(JSValue.object) ?? .null
                case "setAttributeNode": return try map.set(arguments.first, in: bridge)
                default:
                    let attr = try AttributeView.from(arguments.first)
                    guard attr.owner === node else {
                        throw JSHostException("NotFoundError", "No such attribute")
                    }
                    return try map.remove(attr.name, in: bridge)
                }
            }
        }
    }
}
