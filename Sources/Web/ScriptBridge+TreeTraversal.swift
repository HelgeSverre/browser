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

/// What an iterator or walker reads. The object keeps the wrapper of its root.
private final class TraversalState<Traverser> {
    let filter: ScriptTraversalFilter
    let traverser: Traverser

    init(filter: ScriptTraversalFilter, traverser: Traverser) {
        self.filter = filter
        self.traverser = traverser
    }

    static func from(_ receiver: JSValue) throws -> TraversalState {
        guard case .object(let object) = receiver, let state = object.hostState as? TraversalState else {
            throw JSError.type("Invalid traversal receiver")
        }
        return state
    }
}

private let traversalRoot = JSHostSlot("root")

extension ScriptBridge {
    func installTreeTraversal(on prototype: JSHostInterface) {
        // DOM §6.3. A callback interface with constants gets an object that cannot be called.
        let nodeFilter = context.makeHostFunction("NodeFilter", length: 0) { _ in
            throw JSError.type("NodeFilter is not a constructor")
        }
        for (name, value) in nodeFilterConstants {
            nodeFilter.defineConstant(name, value: .number(Double(value)))
        }
        let holder = JSObject()
        holder["constructor"] = .object(nodeFilter)
        context.installGlobalAlias("NodeFilter", for: holder)

        let iteratorPrototype = context.installHostInterface("NodeIterator") { interface in
            typealias State = TraversalState<DOMNodeIterator>
            installTraversalMembers(on: interface, of: DOMNodeIterator.self)
            interface.getter("referenceNode") { [weak self] receiver in
                self?.wrap(try State.from(receiver).traverser.referenceNode) ?? .null
            }
            interface.getter("pointerBeforeReferenceNode") {
                .boolean(try State.from($0).traverser.pointerBeforeReferenceNode)
            }
            for (name, operation) in [
                ("nextNode", DOMNodeIterator.nextNode), ("previousNode", DOMNodeIterator.previousNode),
            ] {
                interface.method(name, length: 0) { [weak self] receiver, _ in
                    self?.wrap(try operation(State.from(receiver).traverser)()) ?? .null
                }
            }
            interface.method("detach", length: 0) { receiver, _ in
                _ = try State.from(receiver)
                return .undefined
            }
        }
        let walkerPrototype = context.installHostInterface("TreeWalker") { interface in
            typealias State = TraversalState<DOMTreeWalker>
            installTraversalMembers(on: interface, of: DOMTreeWalker.self)
            interface.accessor(
                "currentNode",
                get: { [weak self] receiver in
                    self?.wrap(try State.from(receiver).traverser.currentNode) ?? .null
                },
                set: { [weak self] receiver, value in
                    let walker = try State.from(receiver).traverser
                    if let self { walker.currentNode = try wrappedNode(from: value) }
                }
            )
            for (name, operation) in [
                ("parentNode", DOMTreeWalker.parentNode),
                ("firstChild", DOMTreeWalker.firstChild),
                ("lastChild", DOMTreeWalker.lastChild),
                ("previousSibling", DOMTreeWalker.previousSibling),
                ("nextSibling", DOMTreeWalker.nextSibling),
                ("previousNode", DOMTreeWalker.previousNode),
                ("nextNode", DOMTreeWalker.nextNode),
            ] {
                interface.method(name, length: 0) { [weak self] receiver, _ in
                    self?.wrap(try operation(State.from(receiver).traverser)()) ?? .null
                }
            }
        }
        installTraversalFactory("createNodeIterator", creating: iteratorPrototype, on: prototype) {
            DOMNodeIterator(root: $0, filter: $1.filter)
        }
        installTraversalFactory("createTreeWalker", creating: walkerPrototype, on: prototype) {
            DOMTreeWalker(root: $0, filter: $1.filter)
        }
    }

    private func installTraversalMembers<Traverser>(on interface: JSHostInterface, of _: Traverser.Type) {
        typealias State = TraversalState<Traverser>
        interface.getter("root") { receiver in
            _ = try State.from(receiver)
            guard case .object(let object) = receiver else { return .null }
            return traversalRoot[object] ?? .null
        }
        interface.getter("whatToShow") { .number(Double(try State.from($0).filter.mask)) }
        interface.getter("filter") { try State.from($0).filter.value }
    }

    private func installTraversalFactory<Traverser>(
        _ name: String,
        creating result: JSObject,
        on document: JSHostInterface,
        make: @escaping (Node, ScriptTraversalFilter) -> Traverser
    ) {
        document.method(name, length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            _ = try wrappedParent(receiver, as: .document)
            let root = try wrappedNode(from: arguments.first)
            let filter = try ScriptTraversalFilter(bridge: self, arguments: arguments)
            let object = context.makeHostObject(prototype: result)
            traversalRoot[object] = wrap(root)
            object.hostState = TraversalState(filter: filter, traverser: make(root, filter))
            return .object(object)
        }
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
