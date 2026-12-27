import CoreGraphics
import DOM
import Foundation
import JavaScript
import Layout

/// SVG numbers have single precision in Web IDL.
func svgFloat(_ value: Double) -> Double { Double(Float(value)) }

/// The shortest decimal that identifies a single-precision number.
func svgText(_ value: Double) -> String {
    let shortest = Double("\(Float(value))") ?? value
    return shortest == shortest.rounded() && abs(shortest) < 1e15 ? String(Int(shortest)) : "\(shortest)"
}

func svgText(_ values: [Double]) -> String { values.map(svgText).joined(separator: " ") }

/// A length as authored. A calculation has no unit of its own, so it keeps its text.
struct SVGLengthText {
    private static let units = ["", "%", "em", "ex", "px", "cm", "mm", "in", "pt", "pc"]
    private static let pixels: [String: Double] = [
        "": 1, "px": 1, "cm": 96 / 2.54, "mm": 96 / 25.4, "in": 96, "pt": 96 / 72, "pc": 16,
    ]

    let number: Double
    let unit: String
    private var calculation: String?

    init(_ number: Double, unit: String = "") {
        self.number = number
        self.unit = unit
    }

    init?(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let (number, unit) = svgDimension(text) {
            // SVG has no constants for newer units, but their lengths are valid.
            guard
                Self.units.contains(unit)
                    || SVGLengthContext(withoutLayout: nil).value(text, .other) != nil
            else { return nil }
            self.init(number, unit: unit)
        } else {
            guard let value = SVGLengthContext(withoutLayout: nil).value(text, .other) else { return nil }
            self.init(value)
            calculation = text
        }
    }

    /// The constant of a unit on SVGLength. Zero is unknown.
    var type: Int { calculation == nil ? (Self.units.firstIndex(of: unit) ?? -1) + 1 : 0 }
    var text: String { calculation ?? svgText(number) + unit }

    static func unit(_ type: Int) throws -> String {
        guard (1...units.count).contains(type) else {
            throw JSHostException("NotSupportedError", "Unknown length unit")
        }
        return units[type - 1]
    }

    /// User units per unit. Relative units need the element that the length belongs to.
    static func scale(_ unit: String, _ axis: SVGAxis, _ context: () -> SVGLengthContext?) throws -> Double {
        if let scale = pixels[unit] { return scale }
        guard let context = context() else {
            throw JSHostException("NotSupportedError", "Could not resolve a relative length")
        }
        return context.value("1\(unit)", axis) ?? 0
    }

    func value(_ axis: SVGAxis, _ context: () -> SVGLengthContext?) throws -> Double {
        if let calculation { return context()?.value(calculation, axis) ?? number }
        return try number * Self.scale(unit, axis, context)
    }
}

/// A mutable value that a list can hold. An attached value writes through to the list's attribute.
class SVGListItem {
    weak var list: SVGList?
    /// A copy is inserted in place of an item that already belongs to an attribute.
    var isAttached: Bool { list != nil }
    var text: String { "" }

    func copy() -> SVGListItem { SVGListItem() }

    func prepareChange() throws {
        // An edited attribute detaches the items that its previous value had.
        list?.synchronize()
        if list?.isReadOnly == true { throw SVGValues.readOnly }
    }

    func didChange() { list?.serialize() }
}

final class SVGNumberItem: SVGListItem {
    var value: Double
    init(_ value: Double) { self.value = value }
    override var text: String { svgText(value) }
    override func copy() -> SVGListItem { SVGNumberItem(value) }
}

final class SVGTransformItem: SVGListItem {
    private(set) var function: SVGTransformFunction
    init(_ function: SVGTransformFunction) { self.function = function }
    override var text: String { "\(function.kind.rawValue)(\(svgText(function.values)))" }
    override func copy() -> SVGListItem { SVGTransformItem(function) }

    func set(_ function: SVGTransformFunction) throws {
        try prepareChange()
        self.function = function
        didChange()
    }
}

final class SVGLengthItem: SVGListItem {
    private enum Storage {
        case value(SVGLengthText)
        case attribute(Node, String, initial: String, isReadOnly: Bool)
    }
    private var storage: Storage
    private let ownAxis: SVGAxis

    init(_ length: SVGLengthText) {
        storage = .value(length)
        ownAxis = .other
    }

    init(_ node: Node, _ attribute: String, axis: SVGAxis, initial: String, isReadOnly: Bool) {
        storage = .attribute(node, attribute, initial: initial, isReadOnly: isReadOnly)
        ownAxis = axis
    }

    var axis: SVGAxis {
        if case .lengths(let axis)? = list?.kind { return axis }
        return ownAxis
    }

    /// The element whose font and viewport relative units refer to.
    var element: Node? {
        if case .attribute(let node, _, _, _) = storage { return node }
        return list?.owner
    }

    var length: SVGLengthText {
        switch storage {
        case .value(let length): length
        case .attribute(let node, let name, let initial, _):
            node[name].flatMap(SVGLengthText.init) ?? SVGLengthText(initial) ?? SVGLengthText(0)
        }
    }

    override var isAttached: Bool {
        if case .attribute = storage { return true }
        return super.isAttached
    }
    override var text: String { length.text }
    override func copy() -> SVGListItem { SVGLengthItem(length) }

    func set(_ length: SVGLengthText, in values: SVGValues) throws {
        try prepareChange()
        guard case .attribute(let node, let name, _, let isReadOnly) = storage else {
            storage = .value(length)
            return didChange()
        }
        guard !isReadOnly else { throw SVGValues.readOnly }
        values.write(length.text, to: name, on: node)
    }
}

/// An angle on its own or in a marker's `orient` attribute.
final class SVGAngleItem {
    private static let units = ["", "deg", "rad", "grad"]
    static let scales = [1, 1, 180 / Double.pi, 0.9]

    private let owner: (node: Node, isReadOnly: Bool)?
    private var stored = (number: 0.0, type: 1)

    init(owner: (node: Node, isReadOnly: Bool)? = nil) { self.owner = owner }

    static func parse(_ text: String) -> (number: Double, type: Int)? {
        guard let (number, unit) = svgDimension(text), let index = units.firstIndex(of: unit) else {
            return nil
        }
        return (number, index + 1)
    }

    static func scale(_ type: Int) throws -> Double {
        guard (1...units.count).contains(type) else {
            throw JSHostException("NotSupportedError", "Unknown angle unit")
        }
        return scales[type - 1]
    }

    var angle: (number: Double, type: Int) {
        guard let owner else { return stored }
        return owner.node["orient"].flatMap(Self.parse) ?? (0, 1)
    }
    var text: String { svgText(angle.number) + Self.units[angle.type - 1] }

    func set(_ number: Double, _ type: Int, in values: SVGValues) throws {
        guard let owner else {
            stored = (number, type)
            return
        }
        guard !owner.isReadOnly else { throw SVGValues.readOnly }
        values.write(svgText(number) + Self.units[type - 1], to: "orient", on: owner.node)
    }
}

/// SVG 2 §8.3. The `preserveAspectRatio` attribute as its two parts.
final class SVGAspectRatio {
    static let alignments = [
        "none", "xMinYMin", "xMidYMin", "xMaxYMin", "xMinYMid", "xMidYMid", "xMaxYMid", "xMinYMax",
        "xMidYMax", "xMaxYMax",
    ]
    private let node: Node
    private let isReadOnly: Bool

    init(_ node: Node, isReadOnly: Bool) {
        self.node = node
        self.isReadOnly = isReadOnly
    }

    var parts: (align: Int, meetOrSlice: Int) {
        let initial = (align: 6, meetOrSlice: 1)
        let words = (node["preserveAspectRatio"] ?? "").split(whereSeparator: \.isWhitespace)
        guard let first = words.first, words.count <= 2,
            let align = Self.alignments.firstIndex(of: String(first))
        else { return initial }
        switch words.dropFirst().first {
        case nil, "meet": return (align + 1, 1)
        case "slice": return (align + 1, 2)
        default: return initial
        }
    }

    func set(_ align: Int, _ meetOrSlice: Int, in values: SVGValues) throws {
        guard !isReadOnly else { throw SVGValues.readOnly }
        guard (1...Self.alignments.count).contains(align), (1...2).contains(meetOrSlice) else {
            throw JSHostException("NotSupportedError", "Unknown aspect ratio value")
        }
        values.write(
            "\(Self.alignments[align - 1]) \(meetOrSlice == 1 ? "meet" : "slice")",
            to: "preserveAspectRatio",
            on: node
        )
    }
}

/// The base and animated values of one attribute. In the absence of animation both are the same,
/// but the animated value is read-only.
final class SVGAnimatedValue {
    let owner: Node
    let reflection: SVGReflection

    init(_ owner: Node, _ reflection: SVGReflection) {
        self.owner = owner
        self.reflection = reflection
    }

    /// SVG 2 §4.6.7 selects the deprecated attribute only while the primary one is absent.
    var stringAttribute: QualifiedName {
        let name = reflection.attribute
        if name == "href", owner[name] == nil,
            let legacy = owner.attributeList.entry(named: QualifiedName(name, namespace: QualifiedName.xlink))
        {
            return legacy.name
        }
        return QualifiedName(name)
    }
}

/// Creates the value objects of SVG elements and installs their interfaces.
final class SVGValues {
    static let readOnly = JSHostException("NoModificationAllowedError", "Read-only SVG value")

    private(set) weak var bridge: ScriptBridge?
    private var prototypes: [String: JSObject] = [:]
    private let base = JSHostSlot("baseVal")
    private let animated = JSHostSlot("animVal")
    private let matrix = JSHostSlot("matrix")
    /// Scripts sample one path many times, so keep its measured outline.
    private var measured: (data: String, measure: SVGPathMeasure)?

    init(_ bridge: ScriptBridge) {
        self.bridge = bridge
        if case .object(let point)? = bridge.window["DOMPoint"],
            case .object(let prototype)? = point["prototype"]
        {
            prototypes["DOMPoint"] = prototype
        }
        installNumber()
        installLength()
        installAngle()
        installTransform()
        installAspectRatio()
        installUnitTypes()
        installLists()
        installAnimated()
    }

    // MARK: Shared conversions

    func write(_ text: String, to attribute: String, on node: Node) {
        bridge?.changeAttribute(QualifiedName(attribute), on: node, to: .unicode(text))
    }

    func liveBridge() throws -> ScriptBridge {
        guard let bridge else { throw JSError.type("Inactive document") }
        return bridge
    }

    /// Web IDL `float`, which rejects values that single precision cannot hold.
    func float(_ arguments: [JSValue], _ index: Int = 0) throws -> Double {
        guard arguments.indices.contains(index) else { throw JSError.type("Missing number") }
        let number = svgFloat(try liveBridge().context.number(arguments[index]))
        guard number.isFinite else { throw JSError.type("Expected a finite number") }
        return number
    }

    func unsignedShort(_ value: JSValue) throws -> Int {
        Int(UInt16(truncatingIfNeeded: try liveBridge().context.int32(value)))
    }

    func object(_ interface: String, _ state: AnyObject) throws -> JSObject {
        guard let prototype = prototypes[interface] else { throw JSError.type("Missing \(interface)") }
        let object = try liveBridge().context.makeHostObject(prototype: prototype)
        object.hostState = state
        return object
    }

    private func state<State: AnyObject>(_ receiver: JSValue, _ interface: String) throws -> State {
        guard case .object(let object) = receiver, let state = object.hostState as? State else {
            throw JSError.type("Expected an \(interface)")
        }
        return state
    }

    func install(_ name: String, _ configure: (JSHostInterface) -> Void) {
        guard let bridge else { return }
        prototypes[name] = bridge.context.makeLazyHostInterface(name, configure: configure)
    }

    func prototype(named name: String) -> JSObject? {
        prototypes[name]
    }

    // MARK: Element geometry

    /// The geometry of a rendered element's document. Returns nil outside a document.
    func geometry(of node: Node) -> ClientGeometry? {
        guard let (document, geometry) = bridge?.geometryOwner(for: node),
            node.root(composed: true) === document
        else { return nil }
        return geometry
    }

    func lengths(of node: Node) -> SVGLengthContext {
        geometry(of: node)?.svgLengths(of: node) ?? SVGLengthContext(withoutLayout: node)
    }

    func path(of node: Node) -> CGPath? {
        // Style sheets set the geometry of basic shapes, so their outline needs a layout.
        if node.tag != "path", let geometry = geometry(of: node), let path = geometry.svgPath(of: node) {
            return path
        }
        return SVGImage.measurablePath(for: node, lengths: lengths(of: node))
    }

    func measure(of node: Node) -> SVGPathMeasure? {
        guard node.tag == "path" else { return path(of: node).map(SVGPathMeasure.init) }
        guard let data = node["d"] else { return nil }
        if let measured, measured.data == data { return measured.measure }
        guard let measure = path(of: node).map(SVGPathMeasure.init) else { return nil }
        measured = (data, measure)
        return measure
    }

    // MARK: Basic types

    private func installNumber() {
        install("SVGNumber") { interface in
            interface.accessor(
                "value",
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    let item: SVGNumberItem = try state(receiver, "SVGNumber")
                    return .number(svgFloat(item.value))
                },
                set: { [weak self] receiver, input in
                    guard let self else { return }
                    let item: SVGNumberItem = try state(receiver, "SVGNumber")
                    let number = try float([input])
                    try item.prepareChange()
                    item.value = number
                    item.didChange()
                }
            )
        }
    }

    private func installLength() {
        install("SVGLength") { interface in
            func item(_ values: SVGValues, _ receiver: JSValue) throws -> SVGLengthItem {
                try values.state(receiver, "SVGLength")
            }
            func context(_ values: SVGValues, _ item: SVGLengthItem) -> SVGLengthContext? {
                item.element.map(values.lengths)
            }
            interface.getter("unitType") { [weak self] receiver in
                guard let self else { return .undefined }
                return .number(Double(try item(self, receiver).length.type))
            }
            interface.accessor(
                "value",
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    let item = try item(self, receiver)
                    return .number(svgFloat(try item.length.value(item.axis) { context(self, item) }))
                },
                set: { [weak self] receiver, input in
                    guard let self else { return }
                    let item = try item(self, receiver)
                    let number = try float([input])
                    let unit = item.length.type == 0 ? "" : item.length.unit
                    let scale = try SVGLengthText.scale(unit, item.axis) { context(self, item) }
                    // A unit without an extent cannot represent the new length.
                    let length =
                        scale == 0 ? SVGLengthText(number) : SVGLengthText(number / scale, unit: unit)
                    try item.set(length, in: self)
                }
            )
            interface.accessor(
                "valueInSpecifiedUnits",
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    return .number(svgFloat(try item(self, receiver).length.number))
                },
                set: { [weak self] receiver, input in
                    guard let self else { return }
                    let item = try item(self, receiver)
                    try item.set(SVGLengthText(try float([input]), unit: item.length.unit), in: self)
                }
            )
            interface.accessor(
                "valueAsString",
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    return .string(try item(self, receiver).text)
                },
                set: { [weak self] receiver, input in
                    guard let self else { return }
                    let item = try item(self, receiver)
                    guard let length = SVGLengthText(try liveBridge().context.string(input)) else {
                        throw JSHostException("SyntaxError", "Expected a length")
                    }
                    try item.set(length, in: self)
                }
            )
            interface.method("newValueSpecifiedUnits", length: 2) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                let item = try item(self, receiver)
                guard arguments.count >= 2 else { throw JSError.type("Expected a unit and a number") }
                let type = try unsignedShort(arguments[0])
                let number = try float(arguments, 1)
                try item.set(SVGLengthText(number, unit: try SVGLengthText.unit(type)), in: self)
                return .undefined
            }
            interface.method("convertToSpecifiedUnits", length: 1) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                let item = try item(self, receiver)
                guard let input = arguments.first else { throw JSError.type("Expected a unit") }
                let unit = try SVGLengthText.unit(try unsignedShort(input))
                let value = try item.length.value(item.axis) { context(self, item) }
                let scale = try SVGLengthText.scale(unit, item.axis) { context(self, item) }
                guard scale != 0 else {
                    throw JSHostException("NotSupportedError", "The unit has no extent")
                }
                try item.set(SVGLengthText(value / scale, unit: unit), in: self)
                return .undefined
            }
            let names = [
                "UNKNOWN", "NUMBER", "PERCENTAGE", "EMS", "EXS", "PX", "CM", "MM", "IN", "PT", "PC",
            ]
            interface.prototype.defineInterfaceConstants(
                names.enumerated().map { ("SVG_LENGTHTYPE_\($1)", .number(Double($0))) }
            )
        }
    }

    private func installAngle() {
        install("SVGAngle") { interface in
            func item(_ values: SVGValues, _ receiver: JSValue) throws -> SVGAngleItem {
                try values.state(receiver, "SVGAngle")
            }
            interface.getter("unitType") { [weak self] receiver in
                guard let self else { return .undefined }
                return .number(Double(try item(self, receiver).angle.type))
            }
            for property in ["value", "valueInSpecifiedUnits"] {
                func scale(_ item: SVGAngleItem) -> Double {
                    property == "value" ? SVGAngleItem.scales[item.angle.type - 1] : 1
                }
                interface.accessor(
                    property,
                    get: { [weak self] receiver in
                        guard let self else { return .undefined }
                        let item = try item(self, receiver)
                        return .number(svgFloat(item.angle.number * scale(item)))
                    },
                    set: { [weak self] receiver, input in
                        guard let self else { return }
                        let item = try item(self, receiver)
                        try item.set(try float([input]) / scale(item), item.angle.type, in: self)
                    }
                )
            }
            interface.accessor(
                "valueAsString",
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    return .string(try item(self, receiver).text)
                },
                set: { [weak self] receiver, input in
                    guard let self else { return }
                    let item = try item(self, receiver)
                    guard let angle = SVGAngleItem.parse(try liveBridge().context.string(input)) else {
                        throw JSHostException("SyntaxError", "Expected an angle")
                    }
                    try item.set(angle.number, angle.type, in: self)
                }
            )
            interface.method("newValueSpecifiedUnits", length: 2) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                let item = try item(self, receiver)
                guard arguments.count >= 2 else { throw JSError.type("Expected a unit and a number") }
                let type = try unsignedShort(arguments[0])
                let number = try float(arguments, 1)
                _ = try SVGAngleItem.scale(type)
                try item.set(number, type, in: self)
                return .undefined
            }
            interface.method("convertToSpecifiedUnits", length: 1) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                let item = try item(self, receiver)
                guard let input = arguments.first else { throw JSError.type("Expected a unit") }
                let type = try unsignedShort(input)
                let degrees = item.angle.number * SVGAngleItem.scales[item.angle.type - 1]
                try item.set(degrees / SVGAngleItem.scale(type), type, in: self)
                return .undefined
            }
            interface.prototype.defineInterfaceConstants(
                ["UNKNOWN", "UNSPECIFIED", "DEG", "RAD", "GRAD"].enumerated().map {
                    ("SVG_ANGLETYPE_\($1)", .number(Double($0)))
                }
            )
        }
    }

    private func installTransform() {
        install("SVGTransform") { interface in
            func item(_ values: SVGValues, _ receiver: JSValue) throws -> SVGTransformItem {
                try values.state(receiver, "SVGTransform")
            }
            let kinds: [SVGTransformFunction.Kind] = [.matrix, .translate, .scale, .rotate, .skewX, .skewY]
            interface.getter("type") { [weak self] receiver in
                guard let self else { return .undefined }
                let kind = try item(self, receiver).function.kind
                return .number(Double((kinds.firstIndex(of: kind) ?? -1) + 1))
            }
            interface.getter("angle") { [weak self] receiver in
                guard let self else { return .undefined }
                let function = try item(self, receiver).function
                switch function.kind {
                case .rotate, .skewX, .skewY: return .number(svgFloat(function.values[0]))
                case .matrix, .translate, .scale: return .number(0)
                }
            }
            interface.getter("matrix") { [weak self] receiver in
                guard let self, case .object(let object) = receiver else { return .undefined }
                let item = try item(self, receiver)
                if let cached = matrix[object] { return cached }
                let bridge = try liveBridge()
                let value = try DOMMatrix.snapshot(
                    item.function.affine,
                    in: bridge.context,
                    prototype: bridge.matrixPrototype
                )
                if case .object(let live) = value { live.setGeometrySource(SVGTransformMatrix(item)) }
                matrix[object] = value
                return value
            }
            interface.method("setMatrix", length: 0) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                let item = try item(self, receiver)
                try item.set(SVGTransformFunction(try affine(arguments)))
                return .undefined
            }
            let setters: [(String, SVGTransformFunction.Kind, Int)] = [
                ("setTranslate", .translate, 2), ("setScale", .scale, 2), ("setRotate", .rotate, 3),
                ("setSkewX", .skewX, 1), ("setSkewY", .skewY, 1),
            ]
            for (name, kind, count) in setters {
                interface.method(name, length: count) { [weak self] receiver, arguments in
                    guard let self else { return .undefined }
                    let item = try item(self, receiver)
                    var numbers = try (0..<count).map { try float(arguments, $0) }
                    if kind == .rotate, numbers[1] == 0, numbers[2] == 0 { numbers.removeLast(2) }
                    if let function = SVGTransformFunction(kind, numbers) { try item.set(function) }
                    return .undefined
                }
            }
            interface.prototype.defineInterfaceConstants(
                ["UNKNOWN", "MATRIX", "TRANSLATE", "SCALE", "ROTATE", "SKEWX", "SKEWY"].enumerated().map {
                    ("SVG_TRANSFORM_\($1)", .number(Double($0)))
                }
            )
        }
    }

    func affine(_ arguments: [JSValue]) throws -> CGAffineTransform {
        let context = try liveBridge().context
        guard let affine = try DOMMatrixValue.affineTransform(arguments.first ?? .undefined, in: context)
        else { throw JSError.type("Expected a finite matrix") }
        return affine
    }

    private func installAspectRatio() {
        install("SVGPreserveAspectRatio") { interface in
            for (property, isAlignment) in [("align", true), ("meetOrSlice", false)] {
                interface.accessor(
                    property,
                    get: { [weak self] receiver in
                        guard let self else { return .undefined }
                        let ratio: SVGAspectRatio = try state(receiver, "SVGPreserveAspectRatio")
                        return .number(Double(isAlignment ? ratio.parts.align : ratio.parts.meetOrSlice))
                    },
                    set: { [weak self] receiver, input in
                        guard let self else { return }
                        let ratio: SVGAspectRatio = try state(receiver, "SVGPreserveAspectRatio")
                        let value = try unsignedShort(input)
                        let parts = ratio.parts
                        try ratio.set(
                            isAlignment ? value : parts.align,
                            isAlignment ? parts.meetOrSlice : value,
                            in: self
                        )
                    }
                )
            }
            interface.prototype.defineInterfaceConstants(
                (["UNKNOWN"] + SVGAspectRatio.alignments.map { $0.uppercased() }).enumerated().map {
                    ("SVG_PRESERVEASPECTRATIO_\($1)", .number(Double($0)))
                }
                    + ["UNKNOWN", "MEET", "SLICE"].enumerated().map {
                        ("SVG_MEETORSLICE_\($1)", .number(Double($0)))
                    }
            )
        }
    }

    private func installUnitTypes() {
        install("SVGUnitTypes") { interface in
            interface.prototype.defineInterfaceConstants(
                ["UNKNOWN", "USERSPACEONUSE", "OBJECTBOUNDINGBOX"].enumerated().map {
                    ("SVG_UNIT_TYPE_\($1)", .number(Double($0)))
                }
            )
        }
    }

    // MARK: Animated values

    /// The object for one reflected member, which stays the same for the life of the element.
    func reflected(_ member: SVGReflection, on receiver: JSValue, _ node: Node) throws -> JSValue {
        guard case .object(let object) = receiver else { return .undefined }
        if let cached = member.slot[object] { return cached }
        let value: JSObject
        switch member.kind {
        case .points(let animated):
            value = try list(.points, node, member.attribute, isReadOnly: animated)
        case .strings(let separator):
            value = try list(.strings(separator: separator), node, member.attribute, isReadOnly: false)
        default:
            value = try self.object(member.interface, SVGAnimatedValue(node, member))
        }
        member.slot[object] = .object(value)
        return .object(value)
    }

    private func installAnimated() {
        let interfaces = [
            "SVGAnimatedString", "SVGAnimatedNumber", "SVGAnimatedInteger", "SVGAnimatedBoolean",
            "SVGAnimatedEnumeration",
        ]
        for name in interfaces {
            install(name) { interface in
                func value(_ values: SVGValues, _ receiver: JSValue) throws -> SVGAnimatedValue {
                    let value: SVGAnimatedValue = try values.state(receiver, name)
                    guard value.reflection.interface == name else {
                        throw JSError.type("Expected an \(name)")
                    }
                    return value
                }
                interface.accessor(
                    "baseVal",
                    get: { [weak self] receiver in
                        guard let self else { return .undefined }
                        return primitive(try value(self, receiver))
                    },
                    set: { [weak self] receiver, input in
                        guard let self else { return }
                        try setPrimitive(try value(self, receiver), to: input)
                    }
                )
                interface.getter("animVal") { [weak self] receiver in
                    guard let self else { return .undefined }
                    return primitive(try value(self, receiver))
                }
            }
        }
        let objects = [
            "SVGAnimatedLength", "SVGAnimatedAngle", "SVGAnimatedLengthList", "SVGAnimatedNumberList",
            "SVGAnimatedTransformList", "SVGAnimatedRect", "SVGAnimatedPreserveAspectRatio",
        ]
        for name in objects {
            install(name) { interface in
                for (property, slot, isReadOnly) in [("baseVal", base, false), ("animVal", animated, true)] {
                    interface.getter(property) { [weak self] receiver in
                        guard let self, case .object(let object) = receiver else { return .undefined }
                        let value: SVGAnimatedValue = try state(receiver, name)
                        guard value.reflection.interface == name else {
                            throw JSError.type("Expected an \(name)")
                        }
                        if let cached = slot[object] { return cached }
                        let view = JSValue.object(try self.view(value, isReadOnly: isReadOnly))
                        slot[object] = view
                        return view
                    }
                }
            }
        }
    }

    private func view(_ value: SVGAnimatedValue, isReadOnly: Bool) throws -> JSObject {
        let node = value.owner
        let attribute = value.reflection.attribute
        switch value.reflection.kind {
        case .length(let axis, let initial):
            return try object(
                "SVGLength",
                SVGLengthItem(node, attribute, axis: axis, initial: initial, isReadOnly: isReadOnly)
            )
        case .angle: return try object("SVGAngle", SVGAngleItem(owner: (node, isReadOnly)))
        case .aspectRatio:
            return try object("SVGPreserveAspectRatio", SVGAspectRatio(node, isReadOnly: isReadOnly))
        case .lengthList(let axis): return try list(.lengths(axis), node, attribute, isReadOnly: isReadOnly)
        case .numberList: return try list(.numbers, node, attribute, isReadOnly: isReadOnly)
        case .transformList: return try list(.transforms, node, attribute, isReadOnly: isReadOnly)
        case .rect:
            let source = SVGAttributeRect(node, attribute, isReadOnly: isReadOnly, values: self)
            guard
                case .object(let object) = try liveBridge().rectangles.rectangle(.zero, readOnly: isReadOnly)
            else { throw JSError.type("Missing SVGRect") }
            object.setGeometrySource(source)
            source.refresh(object)
            return object
        default: throw JSError.type("Expected an SVG object value")
        }
    }

    /// `number-optional-number` repeats a missing second number.
    private func pair(_ value: SVGAnimatedValue, _ initial: Double) -> [Double] {
        let numbers = value.owner[value.reflection.attribute].map(svgNumbers) ?? []
        return numbers.isEmpty || numbers.count > 2 ? [initial, initial] : [numbers[0], numbers.last ?? 0]
    }

    private func integers(_ value: SVGAnimatedValue, _ initial: Int) -> [Double] {
        let numbers = pair(value, Double(initial))
        return numbers.allSatisfy { Int32(exactly: $0) != nil }
            ? numbers : [Double(initial), Double(initial)]
    }

    private func primitive(_ value: SVGAnimatedValue) -> JSValue {
        let text = value.owner[value.reflection.attribute]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch value.reflection.kind {
        case .string: return .domString(value.owner.attributeList[dom: value.stringAttribute] ?? "")
        case .number(let initial):
            guard let text, let (number, unit) = svgDimension(text), unit.isEmpty || unit == "%" else {
                return .number(initial)
            }
            // Only a gradient offset accepts percentages.
            if unit == "%" {
                return .number(value.owner.tag == "stop" ? svgFloat(number / 100) : initial)
            }
            return .number(svgFloat(number))
        case .integer(let initial): return .number(Double(text.flatMap { Int32($0) } ?? Int32(initial)))
        case .numberPair(let index, let initial): return .number(svgFloat(pair(value, initial)[index]))
        case .integerPair(let index, let initial):
            let numbers = integers(value, initial)
            return .number(numbers[index])
        case .boolean: return .boolean(text == "true")
        case .enumeration(let keywords, let initial):
            return .number(Double(text.flatMap(keywords.firstIndex).map { $0 + 1 } ?? initial))
        case .orientType:
            switch text {
            case "auto": return .number(1)
            // The interface has no constant for the newer keyword.
            case "auto-start-reverse": return .number(0)
            default: return .number(2)
            }
        default: return .undefined
        }
    }

    private func setPrimitive(_ value: SVGAnimatedValue, to input: JSValue) throws {
        let context = try liveBridge().context
        let node = value.owner
        let attribute = value.reflection.attribute
        switch value.reflection.kind {
        case .string:
            let text = try context.domString(input)
            bridge?.changeAttribute(value.stringAttribute, on: node, to: text)
        case .number: write(svgText(try float([input])), to: attribute, on: node)
        case .integer: write(String(try context.int32(input)), to: attribute, on: node)
        case .numberPair(let index, let initial):
            let number = try float([input])
            var numbers = pair(value, initial)
            numbers[index] = number
            write(svgText(numbers), to: attribute, on: node)
        case .integerPair(let index, let initial):
            let number = Double(try context.int32(input))
            var numbers = integers(value, initial)
            numbers[index] = number
            write(numbers.map { String(Int($0)) }.joined(separator: " "), to: attribute, on: node)
        case .boolean: write(input.isTruthy ? "true" : "false", to: attribute, on: node)
        case .enumeration(let keywords, _):
            let index = try unsignedShort(input) - 1
            // SVG 2 §4.6.12 stores an empty string for a number without a keyword.
            write(keywords.indices.contains(index) ? keywords[index] : "", to: attribute, on: node)
        case .orientType:
            let type = try unsignedShort(input)
            write(type == 1 ? "auto" : type == 2 ? "0" : "", to: attribute, on: node)
        default: break
        }
    }
}

/// The matrix of a transform. An edit turns the transform into a matrix.
private final class SVGTransformMatrix: GeometrySource {
    private let item: SVGTransformItem

    init(_ item: SVGTransformItem) { self.item = item }

    func refresh(_ object: JSObject) {
        var matrix = DOMMatrixValue()
        let affine = item.function.affine
        matrix.value.columns.0.x = affine.a
        matrix.value.columns.0.y = affine.b
        matrix.value.columns.1.x = affine.c
        matrix.value.columns.1.y = affine.d
        matrix.value.columns.3.x = affine.tx
        matrix.value.columns.3.y = affine.ty
        object.hostState = GeometrySnapshot(matrix, readOnly: false)
    }

    func prepareChange() throws { try item.prepareChange() }

    func changed(_ object: JSObject) {
        guard let matrix = (object.hostState as? GeometrySnapshot<DOMMatrixValue>)?.value.value else {
            return
        }
        try? item.set(
            SVGTransformFunction(
                CGAffineTransform(
                    a: matrix.columns.0.x,
                    b: matrix.columns.0.y,
                    c: matrix.columns.1.x,
                    d: matrix.columns.1.y,
                    tx: matrix.columns.3.x,
                    ty: matrix.columns.3.y
                )
            )
        )
    }
}

/// Four numbers of an attribute. A missing or invalid attribute reads as zeros.
private final class SVGAttributeRect: GeometrySource {
    private let node: Node
    private let attribute: String
    private let isReadOnly: Bool
    private weak var values: SVGValues?

    init(_ node: Node, _ attribute: String, isReadOnly: Bool, values: SVGValues) {
        self.node = node
        self.attribute = attribute
        self.isReadOnly = isReadOnly
        self.values = values
    }

    func refresh(_ object: JSObject) {
        var numbers = node[attribute].map(svgNumbers) ?? []
        if numbers.count != 4 { numbers = [0, 0, 0, 0] }
        let frame = CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
        object.hostState = GeometrySnapshot(Rectangle(frame), readOnly: isReadOnly)
    }

    func prepareChange() throws {
        if isReadOnly { throw SVGValues.readOnly }
    }

    func changed(_ object: JSObject) {
        guard let value = (object.hostState as? GeometrySnapshot<Rectangle>)?.value else { return }
        values?.write(svgText([value.x, value.y, value.width, value.height]), to: attribute, on: node)
    }
}
