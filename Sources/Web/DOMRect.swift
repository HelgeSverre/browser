import DOM
import Foundation
import JavaScript
import Layout

/// Geometry Interfaces stores signed dimensions. The derived edges follow edits
/// to mutable DOMRects without changing layout or another caller's snapshot.
struct Rectangle: GeometryValue {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    static var fields: [(String, WritableKeyPath<Rectangle, Double>)] {
        [("x", \.x), ("y", \.y), ("width", \.width), ("height", \.height)]
    }

    static func dictionary(_ input: JSValue, in context: JSContext) throws -> Rectangle {
        try GeometrySnapshot.dictionary(
            input,
            in: context,
            defaults: Rectangle(.zero),
            members: fields.sorted { $0.0 < $1.0 }
        )
    }

    var left: Double { (x + width).isNaN ? .nan : min(x, x + width) }
    var top: Double { (y + height).isNaN ? .nan : min(y, y + height) }
    var right: Double { (x + width).isNaN ? .nan : max(x, x + width) }
    var bottom: Double { (y + height).isNaN ? .nan : max(y, y + height) }

    init(_ frame: CGRect) {
        x = frame.origin.x
        y = frame.origin.y
        width = frame.size.width
        height = frame.size.height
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
    let mutable: JSObject
    private let list: JSObject

    @discardableResult
    static func install(in context: JSContext) -> (immutable: JSObject, mutable: JSObject) {
        let interfaces = GeometrySnapshot<Rectangle>.install(
            in: context,
            name: "DOMRect",
            factory: "fromRect",
            defaults: Rectangle(.zero),
            fields: Rectangle.fields,
            derivedProperties: [("top", \.top), ("right", \.right), ("bottom", \.bottom), ("left", \.left)]
        )
        return (interfaces.base.prototype, interfaces.mutable)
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
        object.hostState = GeometrySnapshot(Rectangle(frame), readOnly: readOnly)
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
                        .number(clientGeometry?.resolveViewport().map(value) ?? fallback)
                    },
                    setter: { [weak context] value in context?.setGlobal(name, value: value) }
                )
            }
        }
        expose(["devicePixelRatio"], fallback: 1) { $0.scale }
        expose(["innerWidth"]) { $0.size.width.rounded() }
        expose(["innerHeight"]) { $0.size.height.rounded() }
        for (name, read) in [
            ("outerWidth", { (metrics: WindowMetrics) in metrics.width }),
            ("outerHeight", { (metrics: WindowMetrics) in metrics.height }),
            ("screenX", { (metrics: WindowMetrics) in metrics.x }),
            ("screenLeft", { (metrics: WindowMetrics) in metrics.x }),
            ("screenY", { (metrics: WindowMetrics) in metrics.y }),
            ("screenTop", { (metrics: WindowMetrics) in metrics.y }),
        ] {
            window.defineThrowingAccessor(
                name,
                getter: { [clientWindow] in .number(read(clientWindow.current).rounded()) },
                setter: { [weak context] value in context?.setGlobal(name, value: value) }
            )
        }
        expose(["scrollX", "pageXOffset"]) { $0.scrollOffset.x }
        expose(["scrollY", "pageYOffset"]) { $0.scrollOffset.y }
        installVisualViewport()
        for name in ["scroll", "scrollTo", "scrollBy"] {
            window[name] = .object(
                context.makeHostFunction(name, length: 0) { [weak self] arguments in
                    guard let self else { return .undefined }
                    let promise = try context.makePromise()
                    do {
                        let offsets = try scrollOffsets(arguments)
                        if let top = offsets.top {
                            let target: Double
                            if name == "scrollBy" {
                                let delta = top.isFinite ? top : 0
                                let current = clientGeometry?.resolveViewport()?.scrollOffset.y ?? 0
                                target = current + delta
                            } else {
                                target = top
                            }
                            if clientGeometry?.scrollViewport(to: target, behavior: offsets.behavior) == true
                            {
                                scrollChanged = true
                            }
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

    private func installVisualViewport() {
        let target = visualViewportTarget
        func check(_ receiver: JSValue) throws {
            guard case .object(let object) = receiver, object.hostState === target else {
                throw JSError.type("Expected a VisualViewport")
            }
        }
        let metrics: [(String, Double, (LayoutViewport) -> Double)] = [
            ("offsetLeft", 0, { _ in 0 }),
            ("offsetTop", 0, { _ in 0 }),
            ("pageLeft", 0, { $0.scrollOffset.x }),
            ("pageTop", 0, { $0.scrollOffset.y }),
            ("width", 0, { $0.size.width }),
            ("height", 0, { $0.size.height }),
            ("scale", 1, { _ in 1 }),
        ]
        let prototype = context.installHostInterface("VisualViewport", inheriting: events.targetPrototype) {
            interface in
            for (name, fallback, read) in metrics {
                interface.getter(name) { [weak clientGeometry] receiver in
                    try check(receiver)
                    return .number(clientGeometry?.viewport.map(read) ?? fallback)
                }
            }
            for event in ["resize", "scroll", "scrollend"] {
                interface.accessor(
                    "on\(event)",
                    get: { [weak self] receiver in
                        try check(receiver)
                        return self?.eventListeners.handler(event, on: target) ?? .null
                    },
                    set: { [weak self] receiver, value in
                        try check(receiver)
                        self?.eventListeners.setHandler(event, on: target, to: value)
                    }
                )
            }
        }
        let viewport = context.makeHostObject(prototype: prototype)
        viewport.hostState = target
        register(viewport, for: target)
        window.defineThrowingAccessor(
            "visualViewport",
            getter: { .object(viewport) },
            setter: { [weak context] value in context?.setGlobal("visualViewport", value: value) }
        )
    }

    private func scrollOffsets(
        _ arguments: [JSValue]
    ) throws -> (left: Double?, top: Double?, behavior: ClientGeometry.ScrollBehavior) {
        if arguments.count >= 2 {
            let left = try context.number(arguments[0])
            let top = try context.number(arguments[1])
            return (left, top, .auto)
        }
        let options = arguments.first ?? .undefined
        switch options {
        case .undefined, .null: return (nil, nil, .auto)
        case .object: break
        default: throw JSError.type("Expected a scroll options dictionary")
        }
        // Base dictionary members precede the derived dictionary's left and top.
        func member(_ name: String) throws -> JSValue? {
            let value = try context.property(name, of: options)
            if case .undefined = value { return nil }
            return value
        }
        var behavior: ClientGeometry.ScrollBehavior = .auto
        if let behaviorValue = try member("behavior") {
            guard let parsed = ClientGeometry.ScrollBehavior(rawValue: try context.string(behaviorValue))
            else {
                throw JSError.type("Invalid scroll behavior")
            }
            behavior = parsed
        }
        let left = try member("left").map(context.number)
        let top = try member("top").map(context.number)
        return (left, top, behavior)
    }

    private enum DimensionKind: String {
        case client, offset, scroll
    }

    func geometryOwner(for node: Node) -> (document: Node, geometry: ClientGeometry?) {
        if let page = frames?.owner(of: node) { return (page.document, page.clientGeometry) }
        return (document, clientGeometry)
    }

    private func measuredBox(_ receiver: JSValue, kind: DimensionKind) throws -> ClientBox? {
        let node = try wrappedElement(from: receiver)
        if kind == .offset, node.namespace != .html { throw JSError.type("Expected an HTMLElement") }
        let (targetDocument, geometry) = geometryOwner(for: node)
        guard node.root(composed: true) === targetDocument else { return nil }
        return geometry?.box(for: node)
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
                if kind == .offset || kind == .client {
                    let node = try wrappedElement(from: receiver)
                    if kind == .offset, node.namespace != .html {
                        throw JSError.type("Expected an HTMLElement")
                    }
                    let (targetDocument, geometry) = geometryOwner(for: node)
                    guard node.root(composed: true) === targetDocument else {
                        return .number(0)
                    }
                    if let definite = geometry?.definiteDimension(
                        for: node,
                        isClient: kind == .client,
                        isHorizontal: axis == \.width
                    ) {
                        return .number(definite.rounded())
                    }
                }
                guard let box = try measuredBox(receiver, kind: kind) else {
                    return .number(0)
                }
                let size: CGSize
                switch kind {
                case .client: size = box.size
                case .scroll: size = box.scrollSize
                case .offset:
                    // Each fragment shares the same translation, so it cancels in the border-box size.
                    size = box.layoutRects.reduce(CGRect.null) { $0.union($1) }.size
                }
                return .number(Double(size[keyPath: axis]).rounded())
            }
        }
    }

    func installClientRects(on prototype: JSHostInterface) {
        installDimensions(.client, on: prototype)
        installDimensions(.scroll, on: prototype)
        for (name, axis) in [("clientLeft", \CGPoint.x), ("clientTop", \CGPoint.y)] {
            prototype.getter(name) { [weak self] receiver in
                guard let self else { return .undefined }
                let border = try measuredBox(receiver, kind: .client)?.borderOffset ?? .zero
                return .number(border[keyPath: axis].rounded())
            }
        }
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
        for name in ["scroll", "scrollTo", "scrollBy"] {
            prototype.method(name, length: 0) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                let node = try wrappedElement(from: receiver)
                let offsets = try scrollOffsets(arguments)
                guard node.root(composed: true) === document else { return .undefined }
                if clientGeometry?.scroll(
                    node,
                    toLeft: offsets.left,
                    top: offsets.top,
                    relative: name == "scrollBy",
                    behavior: offsets.behavior
                ) == true {
                    scrollChanged = true
                }
                return .undefined
            }
        }
        for method in ["getClientRects", "getBoundingClientRect"] {
            prototype.method(method, length: 0) { [weak self] receiver, _ in
                guard let self else { return .undefined }
                let node = try wrappedElement(from: receiver)
                let (targetDocument, geometry) = geometryOwner(for: node)
                let frames: [CGRect]
                if node.root(composed: true) === targetDocument {
                    if let box = geometry?.box(for: node) {
                        frames = box.rects
                    } else if node.namespace == .svg {
                        frames = geometry?.svgRects(for: node) ?? []
                    } else {
                        frames = []
                    }
                } else {
                    frames = []
                }
                if method == "getClientRects" { return rectangles.snapshot(frames) }
                let bounds = frames.reduce(CGRect.null) { $1.isEmpty ? $0 : $0.union($1) }
                return rectangles.rectangle(bounds.isNull ? frames.first ?? .zero : bounds)
            }
        }
        prototype.method("checkVisibility", length: 0) { [weak self] receiver, arguments in
            guard let self else { return .boolean(false) }
            let node = try wrappedElement(from: receiver)
            var checkOpacity = false
            var checkVisibilityCSS = false
            var contentVisibilityAuto = false
            if let first = arguments.first {
                switch first {
                case .undefined, .null:
                    break
                case .object:
                    checkOpacity =
                        try context.property("checkOpacity", of: first).isTruthy
                        || context.property("opacityProperty", of: first).isTruthy
                    checkVisibilityCSS =
                        try context.property("checkVisibilityCSS", of: first).isTruthy
                        || context.property("visibilityProperty", of: first).isTruthy
                    contentVisibilityAuto =
                        try context.property("contentVisibilityAuto", of: first).isTruthy
                default:
                    throw JSError.type("checkVisibility options must be an object")
                }
            }
            return .boolean(
                isElementVisible(
                    node,
                    checkOpacity: checkOpacity,
                    checkVisibilityCSS: checkVisibilityCSS,
                    contentVisibilityAuto: contentVisibilityAuto
                )
            )
        }
    }

    private func isElementVisible(
        _ node: Node,
        checkOpacity: Bool,
        checkVisibilityCSS: Bool,
        contentVisibilityAuto: Bool
    ) -> Bool {
        let (targetDocument, _) = geometryOwner(for: node)
        guard node.root(composed: true) === targetDocument else { return false }

        let ownStyle = computedStyle(node, nil)
        let ownDisplay =
            ownStyle["display"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if ownDisplay == "none" || ownDisplay == "contents" { return false }

        if checkVisibilityCSS {
            let vis =
                ownStyle["visibility"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                ?? "visible"
            if vis == "hidden" || vis == "collapse" { return false }
        }

        var cursor: Node? = node
        var isFirst = true
        while let current = cursor, current.isElement {
            let style = isFirst ? ownStyle : computedStyle(current, nil)
            let display = style["display"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            if display == "none" { return false }
            if checkOpacity,
                let rawOpacity = style["opacity"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                let opacity = Double(rawOpacity), opacity <= 0
            {
                return false
            }
            if !isFirst,
                let cv = style["content-visibility"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
            {
                if cv == "hidden" || (contentVisibilityAuto && cv == "auto") { return false }
            }
            isFirst = false
            cursor = current.parent
        }
        return true
    }
}
