import DOM
import Foundation
import JavaScript

struct SVGInterfaces {
    private let element: JSObject
    private let graphics: JSObject
    private let anchor: JSObject
    private let rectangle: JSObject
    private let textContent: JSObject
    private let style: JSObject

    init(_ bridge: ScriptBridge, inheriting parent: JSObject) {
        let context = bridge.context
        let string = context.installHostInterface("SVGAnimatedString") { interface in
            func value(_ receiver: JSValue) throws -> JSValue {
                let binding = try AnimatedString.from(receiver)
                return .domString(binding.owner.attributeList[dom: binding.attribute] ?? "")
            }
            interface.accessor(
                "baseVal",
                get: value,
                set: { [weak bridge] receiver, input in
                    guard let bridge else { return }
                    let binding = try AnimatedString.from(receiver)
                    let text = try bridge.context.domString(input)
                    bridge.changeAttribute(binding.attribute, on: binding.owner, to: text)
                }
            )
            interface.getter("animVal", value)
        }

        func reflect(
            _ property: String,
            attribute: String,
            tag: String? = nil,
            on interface: JSHostInterface
        ) {
            let slot = JSHostSlot(property)
            interface.getter(property) { [weak bridge] receiver in
                guard let bridge else { return .undefined }
                let node = try bridge.wrappedElement(from: receiver)
                guard case .object(let object) = receiver, node.namespace == .svg,
                    tag == nil || node.tag == tag
                else { throw JSError.type("Invalid SVG receiver") }
                if let cached = slot[object] { return cached }
                let wrapper = bridge.context.makeHostObject(prototype: string)
                wrapper.hostState = AnimatedString(owner: node, name: attribute)
                slot[object] = .object(wrapper)
                return .object(wrapper)
            }
        }

        element = context.installHostInterface("SVGElement", inheriting: parent) { interface in
            bridge.installElementPresentation(on: interface, namespace: .svg)
            bridge.installGlobalEventHandlers(on: interface, namespace: .svg)
            bridge.installDataset(on: interface, namespace: .svg)
            bridge.installNonce(on: interface, namespace: .svg)
            reflect("className", attribute: "class", on: interface)
        }
        graphics = context.installHostInterface("SVGGraphicsElement", inheriting: element) { interface in
            interface.method("getBBox", length: 0) { [weak bridge] receiver, _ in
                guard let bridge else { return .undefined }
                let node = try bridge.wrappedElement(from: receiver)
                guard node.namespace == .svg else { throw JSError.type("Expected an SVGGraphicsElement") }
                return bridge.rectangles.rectangle(bridge.clientGeometry?.svgBoundingBox(of: node) ?? .zero)
            }
        }
        let geometry = context.installHostInterface("SVGGeometryElement", inheriting: graphics)
        let animatedLength = SVGLengthBinding.install(in: bridge)
        rectangle = context.installHostInterface("SVGRectElement", inheriting: geometry) { interface in
            for name in ["x", "y", "width", "height", "rx", "ry"] {
                let slot = JSHostSlot(name)
                interface.getter(name) { [weak bridge] receiver in
                    guard let bridge, case .object(let object) = receiver,
                        let node = try? bridge.wrappedElement(from: receiver),
                        node.namespace == .svg, node.tag == "rect"
                    else { throw JSError.type("Expected an SVGRectElement") }
                    if let cached = slot[object] { return cached }
                    let wrapper = bridge.context.makeHostObject(prototype: animatedLength)
                    wrapper.hostState = SVGLengthBinding(node, name)
                    slot[object] = .object(wrapper)
                    return .object(wrapper)
                }
            }
        }
        textContent = context.installHostInterface("SVGTextContentElement", inheriting: graphics) {
            interface in
            interface.method("getNumberOfChars", length: 0) { [weak bridge] receiver, _ in
                guard let bridge, let node = try? bridge.wrappedElement(from: receiver),
                    node.namespace == .svg, ["text", "tspan", "textPath", "textpath"].contains(node.tag)
                else { throw JSError.type("Expected an SVGTextContentElement") }
                // SVG text indices count UTF-16 units after default whitespace processing.
                let words = node.textContent.utf16.split { $0 == 32 || $0 == 9 || $0 == 10 || $0 == 13 }
                return .number(Double(words.reduce(0) { $0 + $1.count } + max(0, words.count - 1)))
            }
        }
        anchor = context.installHostInterface("SVGAElement", inheriting: graphics) { interface in
            reflect("href", attribute: "href", tag: "a", on: interface)
        }
        style = context.installHostInterface("SVGStyleElement", inheriting: element) { interface in
            bridge.installOwnedStyleSheet(on: interface)
        }
    }

    func prototype(for node: Node) -> JSObject {
        switch node.tag {
        case "a": anchor
        case "style": style
        case "rect": rectangle
        case "text", "textPath", "textpath", "tspan": textContent
        case "circle", "defs", "ellipse", "foreignObject", "foreignobject", "g", "image", "line",
            "path", "polygon", "polyline", "svg", "switch", "symbol", "use":
            graphics
        default: element
        }
    }
}

private final class AnimatedString {
    let owner: Node
    private let name: String

    init(owner: Node, name: String) {
        self.owner = owner
        self.name = name
    }

    // SVG 2 §4.6.7 selects the deprecated attribute only while the primary one is absent.
    var attribute: QualifiedName {
        if name == "href", owner[name] == nil,
            let legacy = owner.attributeList.entry(named: QualifiedName(name, namespace: QualifiedName.xlink))
        {
            return legacy.name
        }
        return QualifiedName(name)
    }

    static func from(_ receiver: JSValue) throws -> AnimatedString {
        guard case .object(let object) = receiver, let binding = object.hostState as? AnimatedString else {
            throw JSError.type("Expected an SVGAnimatedString")
        }
        return binding
    }
}

/// Both views read the current attribute. In the absence of animation the
/// animated value follows the base value but remains read-only.
private final class SVGLengthBinding {
    let owner: Node
    let name: String
    enum View { case animatedLength, base, animated }
    let view: View

    init(_ owner: Node, _ name: String, view: View = .animatedLength) {
        self.owner = owner
        self.name = name
        self.view = view
    }

    private var length: (value: Double, unit: Double, scale: Double, suffix: String) {
        let text = (owner[name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let units: [(String, Double, Double)] = [
            ("px", 5, 1), ("cm", 6, 96 / 2.54), ("mm", 7, 96 / 25.4),
            ("in", 8, 96), ("pt", 9, 96 / 72), ("pc", 10, 16), ("", 1, 1),
        ]
        for (suffix, unit, scale) in units where text.hasSuffix(suffix) {
            if let value = Double(text.dropLast(suffix.count)), value.isFinite {
                return (value, unit, scale, suffix)
            }
        }
        return (0, 1, 1, "")
    }

    static func install(in bridge: ScriptBridge) -> JSObject {
        let base = JSHostSlot("baseVal")
        let animated = JSHostSlot("animVal")
        let length = bridge.context.installHostInterface("SVGLength") { interface in
            func binding(_ receiver: JSValue) throws -> SVGLengthBinding {
                guard case .object(let object) = receiver,
                    let value = object.hostState as? SVGLengthBinding, value.view != .animatedLength
                else { throw JSError.type("Expected an SVGLength") }
                return value
            }
            interface.getter("unitType") { .number(try binding($0).length.unit) }
            for property in ["value", "valueInSpecifiedUnits"] {
                interface.accessor(
                    property,
                    get: { receiver in
                        let length = try binding(receiver).length
                        return .number(property == "value" ? length.value * length.scale : length.value)
                    },
                    set: { [weak bridge] receiver, input in
                        guard let bridge else { return }
                        let target = try binding(receiver)
                        guard target.view == .base else {
                            throw JSHostException("NoModificationAllowedError", "Read-only animated length")
                        }
                        let number = try bridge.context.number(input)
                        guard number.isFinite else { throw JSError.type("Expected a finite length") }
                        let length = target.length
                        let value = property == "value" ? number / length.scale : number
                        let text = try bridge.context.string(.number(value)) + length.suffix
                        bridge.changeAttribute(
                            QualifiedName(target.name),
                            on: target.owner,
                            to: .unicode(text)
                        )
                    }
                )
            }
        }
        return bridge.context.installHostInterface("SVGAnimatedLength") { interface in
            for (property, slot) in [("baseVal", base), ("animVal", animated)] {
                interface.getter(property) { [weak bridge] receiver in
                    guard let bridge, case .object(let object) = receiver,
                        let target = object.hostState as? SVGLengthBinding, target.view == .animatedLength
                    else { throw JSError.type("Expected an SVGAnimatedLength") }
                    if let cached = slot[object] { return cached }
                    let wrapper = bridge.context.makeHostObject(prototype: length)
                    wrapper.hostState = SVGLengthBinding(
                        target.owner,
                        target.name,
                        view: property == "animVal" ? .animated : .base
                    )
                    slot[object] = .object(wrapper)
                    return .object(wrapper)
                }
            }
        }
    }
}
