import DOM
import JavaScript

/// Keep the intrinsic prototypes even if script replaces their global bindings.
struct NodeInterfaces {
    let attributes: AttributeInterfaces
    private let document: JSObject
    private let html: JSObject
    private let canvas: JSObject
    private let svg: JSObject
    private let mathML: JSObject
    private let text: JSObject
    private let comment: JSObject

    init(_ bridge: ScriptBridge) {
        let context = bridge.context
        let target = bridge.events.targetPrototype
        let node = context.installHostInterface(
            "Node",
            inheriting: target,
            configure: bridge.installNodePrototype
        )
        attributes = AttributeInterfaces(bridge, inheriting: node)
        document = context.installHostInterface("Document", inheriting: node) { [attributes] interface in
            bridge.installParentNodeMethods(on: interface, forDocument: true)
            attributes.install(onDocument: interface, in: bridge)
            interface.method("createEvent", length: 1) { [weak bridge] receiver, arguments in
                guard let bridge, case .object(let object) = receiver,
                    bridge.nodes[ObjectIdentifier(object)] === bridge.document, let argument = arguments.first
                else {
                    throw JSError.type("Expected a Document and event interface")
                }
                return try bridge.events.createEvent(bridge.context.string(argument))
            }
        }
        let characterData = context.installHostInterface("CharacterData", inheriting: node)
        text = context.installHostInterface("Text", inheriting: characterData)
        comment = context.installHostInterface("Comment", inheriting: characterData)
        let element = context.installHostInterface(
            "Element",
            inheriting: node,
            configure: { [attributes] interface in
                bridge.installElementPrototype(on: interface)
                attributes.install(onElement: interface, in: bridge)
            }
        )
        html = context.installHostInterface("HTMLElement", inheriting: element) {
            bridge.installDataset(on: $0, namespace: .html)
        }
        svg = context.installHostInterface("SVGElement", inheriting: element) {
            bridge.installDataset(on: $0, namespace: .svg)
        }
        mathML = context.installHostInterface("MathMLElement", inheriting: element) {
            bridge.installDataset(on: $0, namespace: .mathML)
        }
        canvas = bridge.canvases.installElement(inheriting: html)
    }

    func prototype(for node: Node) -> JSObject {
        switch node.tag {
        case "#document": document
        case "#text": text
        case "#comment": comment
        default:
            switch node.namespace {
            case .html: node.tag == "canvas" ? canvas : html
            case .svg: svg
            case .mathML: mathML
            }
        }
    }
}
