import DOM
import JavaScript

/// The interfaces of SVG elements. The table in SVGElementTable.swift defines the hierarchy and
/// the reflected attributes. The remaining members are installed here by interface.
final class SVGInterfaces {
    private unowned let bridge: ScriptBridge
    private let parent: JSObject
    private var prototypes: [String: JSObject] = [:]
    private(set) lazy var element: JSObject = prototype(named: "SVGElement")
    /// Installed members refer to the values weakly, so the interfaces keep them alive.
    private lazy var values = SVGValues(bridge)

    private static let definitionsByName: [String: SVGElementInterface] = Dictionary(
        uniqueKeysWithValues: SVGElementInterface.all.map { ($0.name, $0) }
    )

    init(_ bridge: ScriptBridge, inheriting parent: JSObject) {
        self.bridge = bridge
        self.parent = parent
    }

    func valuePrototype(named name: String) -> JSObject? {
        values.prototype(named: name)
    }

    func prototype(named name: String) -> JSObject {
        if let existing = prototypes[name] { return existing }
        guard let definition = Self.definitionsByName[name] else {
            preconditionFailure("Missing SVG definition for \(name)")
        }
        let inherited = definition.parent.map { prototype(named: $0) }
        let values = self.values
        let bridge = self.bridge
        let created = bridge.context.makeLazyHostInterface(name, inheriting: inherited ?? parent) {
            interface in
            interface.lazyAccessors(schema: definition.schema) { [weak values] index, receiver in
                guard let values else { return .undefined }
                let node = try values.element(receiver, name)
                return try values.reflected(definition.members[index], on: receiver, node)
            }
            if !definition.constants.isEmpty {
                interface.lazyConstants(schema: definition.constantSchema) {
                    .number(Double(definition.constant($0)))
                }
            }
            switch name {
            case "SVGElement":
                bridge.installElementPresentation(on: interface, namespace: .svg)
                bridge.installGlobalEventHandlers(on: interface, namespace: .svg)
                bridge.installDataset(on: interface, namespace: .svg)
                bridge.installNonce(on: interface, namespace: .svg)
                values.installAncestors(on: interface)
            case "SVGGraphicsElement": values.installGraphics(on: interface)
            case "SVGGeometryElement": values.installGeometry(on: interface)
            case "SVGTextContentElement": values.installTextContent(on: interface)
            case "SVGSVGElement": values.installFragment(on: interface)
            case "SVGMarkerElement": values.installMarker(on: interface)
            case "SVGAElement":
                for property in ["download", "ping", "rel", "hreflang", "type"] {
                    values.reflect(property, on: interface, name)
                }
                bridge.installTokenList("relList", attribute: "rel", on: interface) { [weak values] in
                    try values?.element($0, name)
                }
                values.installAnchor(on: interface)
            case "SVGStyleElement":
                for property in ["type", "media", "title"] {
                    values.reflect(property, on: interface, name)
                }
                bridge.installOwnedStyleSheet(on: interface)
            case "SVGImageElement": values.installCrossOrigin(on: interface, name)
            case "SVGScriptElement":
                values.reflect("type", on: interface, name)
                values.installCrossOrigin(on: interface, name)
            default: break
            }
        }
        prototypes[name] = created
        return created
    }

    /// Elements that no specification defines stay plain SVG elements.
    func prototype(for node: Node) -> JSObject {
        SVGElementInterface.byTag[node.tag].map { prototype(named: $0) } ?? element
    }
}

extension SVGValues {
    /// Checks that a receiver implements an element interface.
    func element(_ receiver: JSValue, _ interface: String) throws -> Node {
        let node = try liveBridge().wrappedElement(from: receiver)
        guard node.namespace == .svg,
            interface == "SVGElement"
                || SVGElementInterface.tagsByInterface[interface]?.contains(node.tag) == true
        else { throw JSError.type("Expected an \(interface)") }
        return node
    }

    /// A plain string attribute without an animated value.
    fileprivate func reflect(_ property: String, on interface: JSHostInterface, _ name: String) {
        let attribute = QualifiedName(property)
        interface.accessor(
            property,
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return .domString(try element(receiver, name).attributeList[dom: attribute] ?? "")
            },
            set: { [weak self] receiver, input in
                guard let self else { return }
                let node = try element(receiver, name)
                let text = try liveBridge().context.domString(input)
                bridge?.changeAttribute(attribute, on: node, to: text)
            }
        )
    }
}
