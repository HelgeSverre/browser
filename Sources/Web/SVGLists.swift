import DOM
import Foundation
import JavaScript
import Layout
import simd

/// A point in a list. The script object is an ordinary DOMPoint that reports its changes.
private final class SVGPointItem: SVGListItem, GeometrySource {
    private var x: Double
    private var y: Double

    init(_ x: Double, _ y: Double) {
        self.x = x
        self.y = y
    }

    override var text: String { svgText([x, y]) }
    func refresh(_ object: JSObject) {}

    func changed(_ object: JSObject) {
        guard let point = (object.hostState as? DOMPoint.Snapshot)?.value else { return }
        x = point.x
        y = point.y
        didChange()
    }
}

/// SVG 2 §4.4.4. A list that reflects an attribute. Its items are objects with their own
/// identity, which a change of the attribute replaces.
final class SVGList: JSReferenceHolder {
    enum Kind {
        case lengths(SVGAxis)
        case numbers, points, transforms
        case strings(separator: String)

        var interface: String {
            switch self {
            case .lengths: "SVGLengthList"
            case .numbers: "SVGNumberList"
            case .points: "SVGPointList"
            case .transforms: "SVGTransformList"
            case .strings: "SVGStringList"
            }
        }
    }

    struct Entry {
        let value: JSValue
        let item: SVGListItem?
        let string: String
        var text: String { item?.text ?? string }
    }

    let kind: Kind
    let owner: Node
    let isReadOnly: Bool
    private let attribute: String
    private weak var values: SVGValues?
    private var entries: [Entry] = []
    private var text: String?
    private var isParsed = false

    init(_ kind: Kind, _ owner: Node, _ attribute: String, isReadOnly: Bool, values: SVGValues) {
        self.kind = kind
        self.owner = owner
        self.attribute = attribute
        self.isReadOnly = isReadOnly
        self.values = values
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        entries.claimStorage()
        for entry in entries { graph.visit(entry.value) }
    }

    func releaseReferences() { entries = [] }

    var items: [Entry] {
        synchronize()
        return entries
    }

    /// Reads the attribute again if it changed since the last access.
    func synchronize() {
        let current = owner[attribute]
        guard !isParsed || current != text else { return }
        isParsed = true
        text = current
        detach(entries)
        entries = (try? parse(current ?? "")) ?? []
    }

    func serialize() {
        let separator = if case .strings(let separator) = kind { separator } else { " " }
        let updated = entries.map(\.text).joined(separator: separator)
        text = updated
        values?.write(updated, to: attribute, on: owner)
    }

    private func detach(_ entries: some Sequence<Entry>) {
        for entry in entries { entry.item?.list = nil }
    }

    /// Any invalid part empties the list.
    private func parse(_ text: String) throws -> [Entry] {
        guard let values else { return [] }
        func entry(_ interface: String, _ item: SVGListItem) throws -> Entry {
            item.list = self
            return Entry(value: .object(try values.object(interface, item)), item: item, string: "")
        }
        switch kind {
        case .lengths:
            let lengths = svgListTokens(text).map { SVGLengthText($0) }
            guard !lengths.contains(where: { $0 == nil }) else { return [] }
            return try lengths.compactMap { $0 }.map { try entry("SVGLength", SVGLengthItem($0)) }
        case .numbers: return try svgNumbers(text).map { try entry("SVGNumber", SVGNumberItem($0)) }
        case .transforms:
            return try (SVGTransformFunction.parse(text) ?? []).map {
                try entry("SVGTransform", SVGTransformItem($0))
            }
        case .points:
            let numbers = svgNumbers(text)
            // An odd coordinate is an error, but the points before it remain.
            return try stride(from: 0, to: numbers.count - 1, by: 2).map { index in
                try point(SIMD4(numbers[index], numbers[index + 1], 0, 1), in: values)
            }
        case .strings(let separator):
            let parts =
                separator == ","
                ? text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                : svgListTokens(text)
            return parts.filter { !$0.isEmpty }.map { Entry(value: .string($0), item: nil, string: $0) }
        }
    }

    private func point(_ coordinates: SIMD4<Double>, in values: SVGValues) throws -> Entry {
        let object = try values.object("DOMPoint", DOMPoint.Snapshot(coordinates, readOnly: false))
        return attach(object, at: coordinates)
    }

    private func attach(_ point: JSObject, at coordinates: SIMD4<Double>) -> Entry {
        let item = SVGPointItem(coordinates.x, coordinates.y)
        item.list = self
        point.setGeometrySource(item)
        return Entry(value: .object(point), item: item, string: "")
    }

    /// Accepts a new item of the list's type. An item that already belongs somewhere is copied.
    private func adopt(_ input: JSValue) throws -> Entry {
        guard let values else { throw JSError.type("Inactive document") }
        if case .strings = kind {
            let string = try values.liveBridge().context.string(input)
            return Entry(value: .string(string), item: nil, string: string)
        }
        guard case .object(let object) = input else { throw JSError.type("Expected an SVG list item") }
        if case .points = kind {
            let coordinates = try DOMPoint.Snapshot.from(input, mutable: true)
            if let source = object.geometrySource as? SVGPointItem {
                source.list?.synchronize()
                if source.isAttached { return try point(coordinates, in: values) }
            }
            return attach(object, at: coordinates)
        }
        let interface: String
        switch (kind, object.hostState) {
        case (.lengths, is SVGLengthItem): interface = "SVGLength"
        case (.numbers, is SVGNumberItem): interface = "SVGNumber"
        case (.transforms, is SVGTransformItem): interface = "SVGTransform"
        default: throw JSError.type("Expected an item of an \(kind.interface)")
        }
        guard let item = object.hostState as? SVGListItem else { throw JSError.type("Expected an SVG item") }
        item.list?.synchronize()
        guard item.isAttached else {
            item.list = self
            return Entry(value: input, item: item, string: "")
        }
        let copy = item.copy()
        copy.list = self
        return Entry(value: .object(try values.object(interface, copy)), item: copy, string: "")
    }

    private func prepareChange() throws {
        if isReadOnly { throw SVGValues.readOnly }
        synchronize()
    }

    private func checked(_ index: Int) throws -> Int {
        guard entries.indices.contains(index) else {
            throw JSHostException("IndexSizeError", "The index is outside the list")
        }
        return index
    }

    func clear() throws {
        try prepareChange()
        detach(entries)
        entries = []
        serialize()
    }

    func initialize(_ input: JSValue) throws -> JSValue {
        try prepareChange()
        let entry = try adopt(input)
        detach(entries)
        entries = [entry]
        serialize()
        return entry.value
    }

    func item(at index: Int) throws -> JSValue {
        synchronize()
        return entries[try checked(index)].value
    }

    func insert(_ input: JSValue, at index: Int) throws -> JSValue {
        try prepareChange()
        let entry = try adopt(input)
        entries.insert(entry, at: min(index, entries.count))
        serialize()
        return entry.value
    }

    func replace(_ index: Int, with input: JSValue) throws -> JSValue {
        try prepareChange()
        let index = try checked(index)
        let entry = try adopt(input)
        // Converting the new item can run script that shortens the list.
        detach([entries[try checked(index)]])
        entries[index] = entry
        serialize()
        return entry.value
    }

    func remove(at index: Int) throws -> JSValue {
        try prepareChange()
        let entry = entries.remove(at: try checked(index))
        detach([entry])
        serialize()
        return entry.value
    }

    /// Replaces every transform with their product.
    func consolidate() throws -> JSValue {
        try prepareChange()
        guard !entries.isEmpty, let values else { return .null }
        let functions = entries.compactMap { ($0.item as? SVGTransformItem)?.function }
        let combined = SVGTransformItem(SVGTransformFunction(SVGTransformFunction.combined(functions)))
        return try initialize(.object(try values.object("SVGTransform", combined)))
    }
}

extension SVGValues {
    func list(_ kind: SVGList.Kind, _ node: Node, _ attribute: String, isReadOnly: Bool) throws -> JSObject {
        let list = SVGList(kind, node, attribute, isReadOnly: isReadOnly, values: self)
        let object = try object(kind.interface, list)
        object.defineLiveProperties(
            writable: true,
            setIndex: { [weak list] index, input in _ = try list?.replace(index, with: input) },
            keys: { [weak list] in list?.items.indices.map(String.init) ?? [] },
            value: { [weak list] key in
                guard let index = JSObject.arrayIndex(key), let items = list?.items,
                    items.indices.contains(index)
                else { return nil }
                return items[index].value
            }
        )
        return object
    }

    func installLists() {
        let names = ["SVGLengthList", "SVGNumberList", "SVGPointList", "SVGTransformList", "SVGStringList"]
        for name in names {
            install(name) { interface in
                guard let context = bridge?.context else { return }
                func list(_ receiver: JSValue) throws -> SVGList {
                    guard case .object(let object) = receiver, let list = object.hostState as? SVGList,
                        list.kind.interface == name
                    else { throw JSError.type("Expected an \(name)") }
                    return list
                }
                func index(_ context: JSContext?, _ arguments: [JSValue], _ position: Int) throws -> Int {
                    guard let context, arguments.indices.contains(position) else {
                        throw JSError.type("Missing index")
                    }
                    return Int(UInt32(bitPattern: try context.int32(arguments[position])))
                }
                func input(_ arguments: [JSValue], count: Int = 1) throws -> JSValue {
                    guard arguments.count >= count else { throw JSError.type("Missing argument") }
                    return arguments[0]
                }
                for property in ["length", "numberOfItems"] {
                    interface.getter(property) { .number(Double(try list($0).items.count)) }
                }
                interface.method("clear", length: 0) { receiver, _ in
                    try list(receiver).clear()
                    return .undefined
                }
                interface.method("initialize", length: 1) { receiver, arguments in
                    try list(receiver).initialize(try input(arguments))
                }
                interface.method("getItem", length: 1) { [weak context] receiver, arguments in
                    let list = try list(receiver)
                    return try list.item(at: try index(context, arguments, 0))
                }
                interface.method("insertItemBefore", length: 2) { [weak context] receiver, arguments in
                    let list = try list(receiver)
                    let item = try input(arguments, count: 2)
                    return try list.insert(item, at: try index(context, arguments, 1))
                }
                interface.method("replaceItem", length: 2) { [weak context] receiver, arguments in
                    let list = try list(receiver)
                    let item = try input(arguments, count: 2)
                    return try list.replace(try index(context, arguments, 1), with: item)
                }
                interface.method("removeItem", length: 1) { [weak context] receiver, arguments in
                    let list = try list(receiver)
                    return try list.remove(at: try index(context, arguments, 0))
                }
                interface.method("appendItem", length: 1) { receiver, arguments in
                    let list = try list(receiver)
                    return try list.insert(try input(arguments), at: .max)
                }
                context.installArrayLikeIterator(on: interface.prototype)
                guard name == "SVGTransformList" else { return }
                interface.method("createSVGTransformFromMatrix", length: 0) {
                    [weak self] receiver, arguments in
                    _ = try list(receiver)
                    guard let self else { return .undefined }
                    return .object(try transform(from: arguments))
                }
                interface.method("consolidate", length: 0) { receiver, _ in
                    try list(receiver).consolidate()
                }
            }
        }
    }

    func transform(from arguments: [JSValue]) throws -> JSObject {
        try object("SVGTransform", SVGTransformItem(SVGTransformFunction(try affine(arguments))))
    }
}
