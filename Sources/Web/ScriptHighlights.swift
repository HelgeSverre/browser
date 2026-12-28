import CoreGraphics
import DOM
import JavaScript

/// Snapshot of a registered custom highlight (`CSS.highlights`) in registration order.
struct CustomHighlightEntry {
    let name: String
    let priority: Int32
    let ranges: [(startContainer: Node, startOffset: Int, endContainer: Node, endOffset: Int)]
}

/// CSS Custom Highlight API 1 §3 (`Highlight` enum `HighlightType`).
private enum HighlightType: String {
    case highlight
    case spellingError = "spelling-error"
    case grammarError = "grammar-error"
}

private final class HighlightState: JSReferenceHolder {
    private(set) var ranges: [JSObject] = []
    var priority: Int32 = 0
    var type: HighlightType = .highlight

    @discardableResult
    func add(_ range: JSObject) -> Bool {
        guard !ranges.contains(where: { $0 === range }) else { return false }
        ranges.append(range)
        return true
    }

    func has(_ range: JSObject) -> Bool {
        ranges.contains(where: { $0 === range })
    }

    func delete(_ range: JSObject) -> Bool {
        guard let index = ranges.firstIndex(where: { $0 === range }) else { return false }
        ranges.remove(at: index)
        return true
    }

    @discardableResult
    func clear() -> Bool {
        guard !ranges.isEmpty else { return false }
        ranges.removeAll()
        return true
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        ranges.claimStorage()
        for range in ranges { graph.visit(.object(range)) }
    }
}

private final class HighlightCursor: JSReferenceHolder {
    private(set) var snapshot: [JSObject]
    let pairs: Bool
    var index = 0

    init(snapshot: [JSObject], pairs: Bool) {
        self.snapshot = snapshot
        self.pairs = pairs
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        snapshot.claimStorage()
        for range in snapshot { graph.visit(.object(range)) }
    }
}

private final class HighlightRegistryState: JSReferenceHolder {
    private(set) var keys: [String] = []
    private(set) var values: [JSObject] = []
    var onChange: (() -> Void)?

    var count: Int { keys.count }

    func get(_ key: String) -> JSObject? {
        guard let index = keys.firstIndex(of: key) else { return nil }
        return values[index]
    }

    func has(_ key: String) -> Bool {
        keys.contains(key)
    }

    func contains(_ highlight: JSObject) -> Bool {
        values.contains(where: { $0 === highlight })
    }

    @discardableResult
    func set(_ key: String, _ highlight: JSObject) -> Bool {
        if let index = keys.firstIndex(of: key) {
            if values[index] === highlight { return false }
            values[index] = highlight
            return true
        }
        keys.append(key)
        values.append(highlight)
        return true
    }

    func delete(_ key: String) -> Bool {
        guard let index = keys.firstIndex(of: key) else { return false }
        keys.remove(at: index)
        values.remove(at: index)
        return true
    }

    @discardableResult
    func clear() -> Bool {
        guard !keys.isEmpty else { return false }
        keys.removeAll()
        values.removeAll()
        return true
    }

    func pair(at index: Int) -> (String, JSValue)? {
        guard keys.indices.contains(index) else { return nil }
        return (keys[index], .object(values[index]))
    }

    func export() -> [CustomHighlightEntry] {
        var entries: [CustomHighlightEntry] = []
        entries.reserveCapacity(keys.count)
        for (index, key) in keys.enumerated() {
            guard let state = values[index].hostState as? HighlightState else { continue }
            let ranges = state.ranges.compactMap(RangeInterfaces.endpoints(of:))
            guard !ranges.isEmpty else { continue }
            entries.append(CustomHighlightEntry(name: key, priority: state.priority, ranges: ranges))
        }
        return entries
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        keys.claimStorage()
        values.claimStorage()
        for highlight in values { graph.visit(.object(highlight)) }
    }
}

extension ScriptBridge {
    /// Installs CSS Custom Highlight API 1 (`Highlight`, `HighlightRegistry`, and `CSS.highlights`).
    @discardableResult
    func installHighlights(on css: JSObject? = nil, staged: Bool = false)
        -> (highlight: JSObject, registry: JSObject, object: JSObject)
    {
        let context = self.context

        func requireHighlight(_ value: JSValue?) throws -> (JSObject, HighlightState) {
            guard case .object(let object) = value, let state = object.hostState as? HighlightState else {
                throw JSError.type("Expected a Highlight")
            }
            return (object, state)
        }

        func requireRegistry(_ receiver: JSValue) throws -> HighlightRegistryState {
            guard case .object(let object) = receiver,
                let state = object.hostState as? HighlightRegistryState
            else {
                throw JSError.type("Expected a HighlightRegistry")
            }
            return state
        }

        let iteratorPrototype = context.makeHostIteratorPrototype("Highlight Iterator")
        iteratorPrototype.method("next", length: 0) { [weak context] receiver, _ in
            guard let context, case .object(let object) = receiver,
                let cursor = object.hostState as? HighlightCursor
            else { throw JSError.type("Expected a Highlight iterator") }
            let result = try context.makeObject()
            if cursor.snapshot.indices.contains(cursor.index) {
                let value = JSValue.object(cursor.snapshot[cursor.index])
                cursor.index += 1
                result["done"] = .boolean(false)
                result["value"] = cursor.pairs ? try context.makeArray([value, value]) : value
            } else {
                result["done"] = .boolean(true)
                result["value"] = .undefined
            }
            return .object(result)
        }

        let registryState = HighlightRegistryState()
        let notifyIfRegistered: (JSObject) -> Void = { [weak registryState] highlight in
            guard let registryState, registryState.contains(highlight) else { return }
            registryState.onChange?()
        }

        let initHighlight: (JSObject, [JSValue]) throws -> Void = { object, arguments in
            let state = HighlightState()
            for argument in arguments {
                state.add(try RangeInterfaces.requireAbstractRange(argument))
            }
            object.hostState = state
        }
        let highlight =
            staged
            ? context.makeLazyHostInterface("Highlight", length: 0, initialize: initHighlight)
            : context.installHostInterface("Highlight", length: 0, initialize: initHighlight)
        highlight.accessor(
            "priority",
            get: { receiver in .number(Double(try requireHighlight(receiver).1.priority)) },
            set: { [weak context] receiver, value in
                guard let context else { return }
                let (object, state) = try requireHighlight(receiver)
                let next = try context.int32(value)
                if state.priority != next {
                    state.priority = next
                    notifyIfRegistered(object)
                }
            }
        )
        highlight.accessor(
            "type",
            get: { receiver in .string(try requireHighlight(receiver).1.type.rawValue) },
            set: { [weak context] receiver, value in
                guard let context else { return }
                let state = try requireHighlight(receiver).1
                let raw = try context.string(value)
                guard let type = HighlightType(rawValue: raw) else {
                    throw JSError.type(
                        "The provided value '\(raw)' is not a valid enum value of type HighlightType"
                    )
                }
                state.type = type
            }
        )
        highlight.getter("size") { receiver in
            .number(Double(try requireHighlight(receiver).1.ranges.count))
        }
        highlight.method("add", length: 1) { receiver, arguments in
            let (object, state) = try requireHighlight(receiver)
            let range = try RangeInterfaces.requireAbstractRange(arguments.first)
            if state.add(range) { notifyIfRegistered(object) }
            return receiver
        }
        highlight.method("has", length: 1) { receiver, arguments in
            let (_, state) = try requireHighlight(receiver)
            let range = try RangeInterfaces.requireAbstractRange(arguments.first)
            return .boolean(state.has(range))
        }
        highlight.method("delete", length: 1) { receiver, arguments in
            let (object, state) = try requireHighlight(receiver)
            let range = try RangeInterfaces.requireAbstractRange(arguments.first)
            let removed = state.delete(range)
            if removed { notifyIfRegistered(object) }
            return .boolean(removed)
        }
        highlight.method("clear", length: 0) { receiver, _ in
            let (object, state) = try requireHighlight(receiver)
            if state.clear() { notifyIfRegistered(object) }
            return .undefined
        }
        for name in ["values", "entries"] {
            highlight.method(name, length: 0) { [weak context] receiver, _ in
                let (_, state) = try requireHighlight(receiver)
                guard let context else { return .undefined }
                let object = context.makeHostObject(prototype: iteratorPrototype.prototype)
                object.hostState = HighlightCursor(snapshot: state.ranges, pairs: name == "entries")
                return .object(object)
            }
        }
        highlight.prototype["keys"] = highlight.prototype["values"]
        context.installIterator(on: highlight.prototype, method: "values")
        highlight.method("forEach", length: 1) { [weak context] receiver, arguments in
            let (_, state) = try requireHighlight(receiver)
            guard let context else { return .undefined }
            let callback = try context.callback(from: arguments.first ?? .undefined)
            let thisArg = arguments.dropFirst().first ?? .undefined
            for range in state.ranges {
                try context.hostIterationStep()
                let value = JSValue.object(range)
                _ = try context.invokeCallback(
                    callback,
                    this: thisArg,
                    arguments: [value, value, receiver]
                )
            }
            return .undefined
        }

        let configureRegistry: (JSHostInterface) -> Void = { interface in
            interface.getter("size") { receiver in
                .number(Double(try requireRegistry(receiver).count))
            }
            interface.method("get", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                let state = try requireRegistry(receiver)
                guard let first = arguments.first else {
                    throw JSError.type("HighlightRegistry.get requires 1 argument")
                }
                let key = try context.string(first)
                return state.get(key).map(JSValue.object) ?? .undefined
            }
            interface.method("has", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .boolean(false) }
                let state = try requireRegistry(receiver)
                guard let first = arguments.first else {
                    throw JSError.type("HighlightRegistry.has requires 1 argument")
                }
                return .boolean(state.has(try context.string(first)))
            }
            interface.method("set", length: 2) { [weak context] receiver, arguments in
                guard let context else { return receiver }
                let state = try requireRegistry(receiver)
                guard arguments.count >= 2 else {
                    throw JSError.type("HighlightRegistry.set requires 2 arguments")
                }
                let key = try context.string(arguments[0])
                let (highlightObject, _) = try requireHighlight(arguments[1])
                if state.set(key, highlightObject) { state.onChange?() }
                return receiver
            }
            interface.method("delete", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .boolean(false) }
                let state = try requireRegistry(receiver)
                guard let first = arguments.first else {
                    throw JSError.type("HighlightRegistry.delete requires 1 argument")
                }
                let removed = state.delete(try context.string(first))
                if removed { state.onChange?() }
                return .boolean(removed)
            }
            interface.method("clear", length: 0) { receiver, _ in
                let state = try requireRegistry(receiver)
                if state.clear() { state.onChange?() }
                return .undefined
            }
            interface.method("highlightsFromPoint", length: 2) {
                [weak self, weak context] receiver, arguments in
                guard let self, let context else { return .undefined }
                let state = try requireRegistry(receiver)
                guard arguments.count >= 2 else {
                    throw JSError.type("highlightsFromPoint requires x and y coordinates")
                }
                let x = try context.number(arguments[0])
                let y = try context.number(arguments[1])
                guard x.isFinite, y.isFinite else {
                    throw JSError.type("highlightsFromPoint coordinates must be finite")
                }

                var allowedShadowRoots = Set<ObjectIdentifier>()
                if let options = arguments.dropFirst(2).first {
                    switch options {
                    case .undefined, .null:
                        break
                    case .object:
                        let rootsValue = try context.property("shadowRoots", of: options)
                        if case .undefined = rootsValue { break }
                        for value in try context.iterate(rootsValue) {
                            guard let root = try self.treeNode(from: value), root.shadowOptions != nil else {
                                throw JSError.type(
                                    "HighlightsFromPointOptions.shadowRoots must contain ShadowRoot objects"
                                )
                            }
                            allowedShadowRoots.insert(ObjectIdentifier(root))
                        }
                    default:
                        throw JSError.type("HighlightsFromPointOptions must be an object")
                    }
                }

                guard let geometry = self.clientGeometry,
                    let viewport = geometry.viewport,
                    x >= 0, y >= 0,
                    x < viewport.size.width, y < viewport.size.height
                else {
                    return try context.makeArray([])
                }
                let point = CGPoint(x: x, y: y)
                guard
                    let hits = geometry.measureText({ layout, scroll in
                        var result: [(index: Int, highlight: JSObject, priority: Int32, ranges: [JSObject])] =
                            []
                        for (index, highlight) in state.values.enumerated() {
                            guard let highlightState = highlight.hostState as? HighlightState else {
                                continue
                            }
                            var ranges: [JSObject] = []
                            for range in highlightState.ranges {
                                guard let endpoints = RangeInterfaces.endpoints(of: range),
                                    endpoints.startContainer.root(composed: true) === self.document,
                                    endpoints.endContainer.root(composed: true) === self.document
                                else { continue }
                                let rangeRoot = endpoints.startContainer.root(composed: false)
                                guard rangeRoot === endpoints.endContainer.root(composed: false),
                                    rangeRoot.shadowOptions == nil
                                        || allowedShadowRoots.contains(ObjectIdentifier(rangeRoot)),
                                    let selection = layout.textSelection(
                                        startContainer: endpoints.startContainer,
                                        startOffset: endpoints.startOffset,
                                        endContainer: endpoints.endContainer,
                                        endOffset: endpoints.endOffset,
                                        scroll: scroll
                                    ),
                                    layout.selectionRects(for: selection, scroll: scroll).contains(where: {
                                        $0.contains(point)
                                    })
                                else { continue }
                                ranges.append(range)
                            }
                            guard !ranges.isEmpty else { continue }
                            result.append((index, highlight, highlightState.priority, ranges))
                        }
                        return result
                    })
                else {
                    return try context.makeArray([])
                }

                let ordered = hits.sorted {
                    $0.priority != $1.priority ? $0.priority > $1.priority : $0.index > $1.index
                }
                return try context.makeArray(
                    ordered.map { hit in
                        let result = try context.makeObject()
                        result["highlight"] = .object(hit.highlight)
                        result["ranges"] = try context.makeArray(hit.ranges.map(JSValue.object))
                        return .object(result)
                    }
                )
            }
            context.installPairIteration(
                "HighlightRegistry",
                on: interface,
                require: requireRegistry,
                pair: { state, index in state.pair(at: index) }
            )
        }
        let registryPrototype =
            staged
            ? context.makeLazyHostInterface("HighlightRegistry", configure: configureRegistry)
            : context.installHostInterface("HighlightRegistry", configure: configureRegistry)

        let registry = context.makeHostObject(prototype: registryPrototype)
        registryState.onChange = { [weak self] in
            guard let self else { return }
            self.needsPaint = true
            self.onHighlightsChange?()
        }
        customHighlightLayers = { [weak registryState] in
            registryState?.export() ?? []
        }
        registry.hostState = registryState
        css?.defineAccessor("highlights", getter: { .object(registry) })
        return (highlight.prototype, registryPrototype, registry)
    }
}
