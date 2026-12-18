import Foundation
import JavaScript
import Layout

/// Geometry Interfaces stores signed dimensions. The derived edges follow edits
/// to mutable DOMRects without changing layout or another caller's snapshot.
private struct Rectangle: Sendable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    let readOnly: Bool

    var left: Double { (x + width).isNaN ? .nan : min(x, x + width) }
    var top: Double { (y + height).isNaN ? .nan : min(y, y + height) }
    var right: Double { (x + width).isNaN ? .nan : max(x, x + width) }
    var bottom: Double { (y + height).isNaN ? .nan : max(y, y + height) }

    init(_ frame: CGRect, readOnly: Bool) {
        x = frame.origin.x
        y = frame.origin.y
        width = frame.size.width
        height = frame.size.height
        self.readOnly = readOnly
    }

    /// A setter replaces the snapshot on one wrapper, leaving any already
    /// serialized values and wrappers in other realms unchanged.
    final class Snapshot: JSImmutableClone {
        let value: Rectangle
        var structuredCloneByteCount: Int { 4 * MemoryLayout<Double>.size }

        init(_ value: Rectangle) { self.value = value }
    }

    static func from(_ receiver: JSValue, mutable: Bool = false) throws -> Rectangle {
        guard case .object(let object) = receiver, let rect = object.hostState as? Snapshot,
            !mutable || !rect.value.readOnly
        else { throw JSError.type("Expected a rectangle") }
        return rect.value
    }
}

private final class RectangleList {
    let count: Int
    init(_ count: Int) { self.count = count }

    static func from(_ receiver: JSValue) throws -> RectangleList {
        guard case .object(let object) = receiver, let list = object.hostState as? RectangleList else {
            throw JSError.type("Expected a DOMRectList")
        }
        return list
    }
}

struct RectangleInterfaces {
    private let context: JSContext
    private let immutable: JSObject
    private let mutable: JSObject
    private let list: JSObject

    @discardableResult
    static func install(in context: JSContext) -> (immutable: JSObject, mutable: JSObject) {
        let fields: [(String, WritableKeyPath<Rectangle, Double>)] = [
            ("x", \.x), ("y", \.y), ("width", \.width), ("height", \.height),
        ]
        let properties: [(String, KeyPath<Rectangle, Double>)] =
            fields.map { ($0.0, $0.1) } + [
                ("top", \.top), ("right", \.right), ("bottom", \.bottom), ("left", \.left),
            ]
        func install(_ name: String, parent: JSObject? = nil) -> JSHostInterface {
            let readOnly = parent == nil
            let interface = context.installHostInterface(name, length: 0, inheriting: parent) {
                [weak context] object, arguments in
                guard let context else { return }
                var rect = Rectangle(.zero, readOnly: readOnly)
                for ((_, field), argument) in zip(fields, arguments) {
                    if case .undefined = argument { continue }
                    rect[keyPath: field] = try context.number(argument)
                }
                object.hostState = Rectangle.Snapshot(rect)
            }
            let prototype = interface.prototype
            if case .object(let constructor) = prototype["constructor"] {
                // Web IDL converts dictionary members in lexicographic order.
                let members = fields.sorted { $0.0 < $1.0 }
                constructor["fromRect"] = .object(
                    context.makeHostFunction("fromRect", length: 0) {
                        [weak context, weak prototype] arguments in
                        guard let context, let prototype else { return .undefined }
                        var rect = Rectangle(.zero, readOnly: readOnly)
                        let input = arguments.first ?? .undefined
                        switch input {
                        case .undefined, .null: break
                        case .object:
                            for (name, field) in members {
                                let value = try context.property(name, of: input)
                                if case .undefined = value { continue }
                                rect[keyPath: field] = try context.number(value)
                            }
                        default: throw JSError.type("Expected a rectangle dictionary")
                        }
                        let object = context.makeHostObject(prototype: prototype)
                        object.hostState = Rectangle.Snapshot(rect)
                        return .object(object)
                    }
                )
            }
            return interface
        }
        let base = install("DOMRectReadOnly")
        let immutable = base.prototype
        for (name, property) in properties {
            base.getter(name) { .number(try Rectangle.from($0)[keyPath: property]) }
        }
        base.method("toJSON", length: 0) { [weak context] receiver, _ in
            let rect = try Rectangle.from(receiver)
            guard let object = try context?.makeObject() else { return .undefined }
            for (name, property) in properties { object[name] = .number(rect[keyPath: property]) }
            return .object(object)
        }
        let derived = install("DOMRect", parent: immutable)
        let mutable = derived.prototype
        context.registerClonePrototype(for: Rectangle.Snapshot.self) {
            $0.value.readOnly ? immutable : mutable
        }
        for (name, field) in fields {
            derived.accessor(
                name,
                get: { .number(try Rectangle.from($0, mutable: true)[keyPath: field]) },
                set: { [weak context] receiver, value in
                    _ = try Rectangle.from(receiver, mutable: true)
                    guard let context, case .object(let object) = receiver else { return }
                    // Converting a value may run script that edits another coordinate.
                    let number = try context.number(value)
                    var rect = try Rectangle.from(receiver)
                    rect[keyPath: field] = number
                    object.hostState = Rectangle.Snapshot(rect)
                }
            )
        }
        return (immutable, mutable)
    }

    init(_ context: JSContext) {
        self.context = context
        (immutable, mutable) = Self.install(in: context)
        context.installGlobalAlias("SVGRect", for: mutable)
        list = context.installHostInterface("DOMRectList") { interface in
            interface.getter("length") { .number(Double(try RectangleList.from($0).count)) }
            interface.method("item", length: 1) { [weak context] receiver, arguments in
                let list = try RectangleList.from(receiver)
                guard let context, let argument = arguments.first else { throw JSError.type("Missing index") }
                let index = Int(UInt32(bitPattern: try context.int32(argument)))
                guard index < list.count, case .object(let object) = receiver else { return .null }
                return object[String(index)] ?? .null
            }
            context.installArrayLikeIterator(on: interface.prototype)
        }
    }

    func rectangle(_ frame: CGRect, readOnly: Bool = false) -> JSValue {
        let object = context.makeHostObject(prototype: readOnly ? immutable : mutable)
        object.hostState = Rectangle.Snapshot(Rectangle(frame, readOnly: readOnly))
        return .object(object)
    }

    func snapshot(_ frames: [CGRect]) -> JSValue {
        let object = context.makeHostObject(prototype: list)
        object.hostState = RectangleList(frames.count)
        for (index, frame) in frames.enumerated() {
            object.defineConstant(String(index), value: rectangle(frame))
        }
        return .object(object)
    }
}

extension ScriptBridge {
    func installViewportMetrics() {
        func expose(_ names: [String], fallback: Double = 0, value: @escaping (LayoutViewport) -> Double) {
            for name in names {
                window.defineThrowingAccessor(
                    name,
                    getter: { [weak clientGeometry] in
                        .number(clientGeometry?.viewport.map(value) ?? fallback)
                    },
                    setter: { [weak context] value in context?.setGlobal(name, value: value) }
                )
            }
        }
        expose(["devicePixelRatio"], fallback: 1) { $0.scale }
        expose(["innerWidth"]) { $0.size.width.rounded() }
        expose(["innerHeight"]) { $0.size.height.rounded() }
        expose(["scrollX", "pageXOffset"]) { $0.scrollOffset.x }
        expose(["scrollY", "pageYOffset"]) { $0.scrollOffset.y }
        for name in ["scroll", "scrollTo"] {
            window[name] = .object(
                context.makeHostFunction(name, length: 0) { [weak self] arguments in
                    guard let self else { return .undefined }
                    let promise = try context.makePromise()
                    do {
                        if let top = try viewportScrollTop(arguments),
                            clientGeometry?.scrollViewport(to: top) == true
                        {
                            scrollChanged = true
                        }
                        // The viewport currently completes scroll requests synchronously.
                        let result = try context.makeObject()
                        result["interrupted"] = .boolean(false)
                        try context.resolve(promise, with: .object(result))
                    } catch {
                        try context.reject(promise, because: error)
                    }
                    return promise.value
                }
            )
        }
    }

    private func viewportScrollTop(_ arguments: [JSValue]) throws -> Double? {
        // The viewport scrolls vertically, but both coordinates must undergo Web IDL conversion.
        if arguments.count >= 2 {
            _ = try context.number(arguments[0])
            return try context.number(arguments[1])
        }
        let options = arguments.first ?? .undefined
        switch options {
        case .undefined, .null: return nil
        case .object: break
        default: throw JSError.type("Expected a scroll options dictionary")
        }
        // Base dictionary members precede the derived dictionary's left and top.
        func member(_ name: String) throws -> JSValue? {
            let value = try context.property(name, of: options)
            if case .undefined = value { return nil }
            return value
        }
        if let behavior = try member("behavior") {
            switch try context.string(behavior) {
            case "auto", "instant", "smooth": break
            default: throw JSError.type("Invalid scroll behavior")
            }
        }
        if let left = try member("left") { _ = try context.number(left) }
        return try member("top").map(context.number)
    }

    private enum DimensionKind: String {
        case client, offset, scroll
    }

    private func measuredBox(_ receiver: JSValue, kind: DimensionKind) throws -> ClientBox? {
        let node = try wrappedElement(from: receiver)
        if kind == .offset, node.namespace != .html { throw JSError.type("Expected an HTMLElement") }
        guard node.root(composed: true) === document else { return nil }
        return clientGeometry?.box(for: node)
    }

    func installOffsets(on prototype: JSHostInterface) {
        installDimensions(.offset, on: prototype)
        prototype.getter("offsetParent") { [weak self] receiver in
            guard let self else { return .undefined }
            return wrap(try measuredBox(receiver, kind: .offset)?.offsetParent)
        }
        for (name, axis) in [("offsetLeft", \CGPoint.x), ("offsetTop", \CGPoint.y)] {
            prototype.getter(name) { [weak self] receiver in
                guard let self else { return .undefined }
                let point = try measuredBox(receiver, kind: .offset)?.offset ?? .zero
                return .number(Double(point[keyPath: axis]).rounded())
            }
        }
    }

    private func installDimensions(_ kind: DimensionKind, on prototype: JSHostInterface) {
        for (name, axis) in [("Width", \CGSize.width), ("Height", \CGSize.height)] {
            prototype.getter(kind.rawValue + name) { [weak self] receiver in
                guard let self else { return .undefined }
                guard let box = try measuredBox(receiver, kind: kind) else {
                    return .number(0)
                }
                let size: CGSize
                switch kind {
                case .client: size = box.size
                case .scroll: size = box.scrollSize
                case .offset:
                    // Each fragment shares the same translation, so it cancels in the border-box size.
                    size = box.rects.reduce(CGRect.null) { $0.union($1) }.size
                }
                return .number(Double(size[keyPath: axis]).rounded())
            }
        }
    }

    func installClientRects(on prototype: JSHostInterface) {
        installDimensions(.client, on: prototype)
        installDimensions(.scroll, on: prototype)
        for (name, axis) in [("scrollLeft", \CGPoint.x), ("scrollTop", \CGPoint.y)] {
            prototype.accessor(
                name,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    let position = try measuredBox(receiver, kind: .scroll)?.scrollOffset ?? .zero
                    return .number(position[keyPath: axis])
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let node = try wrappedElement(from: receiver)
                    let number = try context.number(value)
                    guard node.root(composed: true) === document else { return }
                    if clientGeometry?.scroll(node, axis: axis, to: number) == true { scrollChanged = true }
                }
            )
        }
        for method in ["getClientRects", "getBoundingClientRect"] {
            prototype.method(method, length: 0) { [weak self] receiver, _ in
                guard let self else { return .undefined }
                let node = try wrappedElement(from: receiver)
                let frames =
                    node.root(composed: false) === document ? clientGeometry?.box(for: node)?.rects ?? [] : []
                if method == "getClientRects" { return rectangles.snapshot(frames) }
                let bounds = frames.reduce(CGRect.null) { $1.isEmpty ? $0 : $0.union($1) }
                return rectangles.rectangle(bounds.isNull ? frames.first ?? .zero : bounds)
            }
        }
    }
}
