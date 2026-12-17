import DOM
import JavaScript

/// Web IDL callback interfaces can be functions or objects with a method
/// looked up anew for each call. The active flag belongs to the traverser.
private final class ScriptTraversalFilter {
    private weak var bridge: ScriptBridge?
    private let callback: JSCallback?
    private var active = false
    let mask: UInt32
    let value: JSValue

    init(bridge: ScriptBridge, arguments: [JSValue]) throws {
        self.bridge = bridge
        let context = bridge.context
        switch arguments.dropFirst().first {
        case nil, .undefined?: mask = .max
        case let argument?: mask = UInt32(bitPattern: try context.int32(argument))
        }
        switch arguments.dropFirst(2).first {
        case nil, .undefined?, .null?: value = .null
        case .object(let object)?: value = .object(object)
        default: throw JSError.type("NodeFilter must be an object")
        }
        callback = try? context.callback(from: value)
    }

    func filter(_ node: Node) throws -> DOMTraversalFilterResult {
        guard !active else { throw JSHostException("InvalidStateError", "NodeFilter is already active") }
        guard mask & (1 << (node.nodeType - 1)) != 0 else { return .skip }
        guard case .object = value else { return .accept }
        guard let bridge else { throw JSError.host("Traversal realm is unavailable") }
        active = true
        defer { active = false }
        let context = bridge.context
        let method = try callback ?? context.callback(from: context.property("acceptNode", of: value))
        let result = try context.invokeCallback(
            method,
            this: callback == nil ? value : .undefined,
            arguments: [bridge.wrap(node)]
        )
        return DOMTraversalFilterResult(rawValue: UInt16(truncatingIfNeeded: try context.int32(result)))
            ?? .other
    }
}

extension ScriptBridge {
    func installTreeTraversal(on prototype: JSHostInterface) {
        let nodeFilter = JSObject()
        for (name, value) in nodeFilterConstants {
            nodeFilter.defineConstant(name, value: .number(Double(value)))
        }
        window["NodeFilter"] = .object(nodeFilter)

        let iteratorPrototype = context.installHostInterface("NodeIterator")
        prototype.method("createNodeIterator", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            _ = try wrappedParent(receiver, as: .document)
            let root = try wrappedNode(from: arguments.first)
            let filter = try ScriptTraversalFilter(bridge: self, arguments: arguments)
            let iterator = DOMNodeIterator(root: root, filter: filter.filter)
            let object = traversalObject(prototype: iteratorPrototype, root: root, filter: filter)
            object.defineAccessor(
                "referenceNode",
                getter: { [weak self] in self?.wrap(iterator.referenceNode) ?? .null }
            )
            object.defineAccessor(
                "pointerBeforeReferenceNode",
                getter: { .boolean(iterator.pointerBeforeReferenceNode) }
            )
            object.defineHostFunction("nextNode") { [weak self] _ in
                self?.wrap(try iterator.nextNode()) ?? .null
            }
            object.defineHostFunction("previousNode") { [weak self] _ in
                self?.wrap(try iterator.previousNode()) ?? .null
            }
            object.defineHostFunction("detach") { _ in .undefined }
            return .object(object)
        }

        let walkerPrototype = context.installHostInterface("TreeWalker")
        prototype.method("createTreeWalker", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            _ = try wrappedParent(receiver, as: .document)
            let root = try wrappedNode(from: arguments.first)
            let filter = try ScriptTraversalFilter(bridge: self, arguments: arguments)
            let walker = DOMTreeWalker(root: root, filter: filter.filter)
            let object = traversalObject(prototype: walkerPrototype, root: root, filter: filter)
            object.defineThrowingAccessor(
                "currentNode",
                getter: { [weak self] in self?.wrap(walker.currentNode) ?? .null },
                setter: { [weak self] value in
                    guard let self else { return }
                    walker.currentNode = try self.wrappedNode(from: value)
                }
            )
            for (name, operation) in [
                ("parentNode", walker.parentNode),
                ("firstChild", walker.firstChild),
                ("lastChild", walker.lastChild),
                ("previousSibling", walker.previousSibling),
                ("nextSibling", walker.nextSibling),
                ("previousNode", walker.previousNode),
                ("nextNode", walker.nextNode),
            ] {
                object.defineHostFunction(name) { [weak self] _ in self?.wrap(try operation()) ?? .null }
            }
            return .object(object)
        }
    }

    private func traversalObject(prototype: JSObject, root: Node, filter: ScriptTraversalFilter) -> JSObject {
        let object = context.makeHostObject(prototype: prototype)
        JSHostSlot("root")[object] = wrap(root)
        object.defineAccessor("root", getter: { [weak self] in self?.wrap(root) ?? .null })
        object.defineAccessor("whatToShow", getter: { .number(Double(filter.mask)) })
        object.defineAccessor("filter", getter: { filter.value })
        return object
    }
}

private let nodeFilterConstants: [(String, UInt32)] = [
    ("FILTER_ACCEPT", 1), ("FILTER_REJECT", 2), ("FILTER_SKIP", 3),
    ("SHOW_ALL", .max), ("SHOW_ELEMENT", 0x1), ("SHOW_ATTRIBUTE", 0x2),
    ("SHOW_TEXT", 0x4), ("SHOW_CDATA_SECTION", 0x8), ("SHOW_ENTITY_REFERENCE", 0x10),
    ("SHOW_ENTITY", 0x20), ("SHOW_PROCESSING_INSTRUCTION", 0x40), ("SHOW_COMMENT", 0x80),
    ("SHOW_DOCUMENT", 0x100), ("SHOW_DOCUMENT_TYPE", 0x200),
    ("SHOW_DOCUMENT_FRAGMENT", 0x400), ("SHOW_NOTATION", 0x800),
]
