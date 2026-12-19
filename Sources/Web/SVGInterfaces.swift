import DOM
import JavaScript

struct SVGInterfaces {
    private let element: JSObject
    private let graphics: JSObject
    private let anchor: JSObject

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
            bridge.installGlobalEventHandlers(on: interface, namespace: .svg)
            bridge.installDataset(on: interface, namespace: .svg)
            bridge.installNonce(on: interface, namespace: .svg)
            reflect("className", attribute: "class", on: interface)
        }
        graphics = context.installHostInterface("SVGGraphicsElement", inheriting: element)
        anchor = context.installHostInterface("SVGAElement", inheriting: graphics) { interface in
            reflect("href", attribute: "href", tag: "a", on: interface)
        }
    }

    func prototype(for node: Node) -> JSObject {
        switch node.tag {
        case "a": anchor
        case "circle", "defs", "ellipse", "foreignObject", "foreignobject", "g", "image", "line",
            "path", "polygon", "polyline", "rect", "svg", "switch", "symbol", "text", "textPath",
            "textpath", "tspan", "use":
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
